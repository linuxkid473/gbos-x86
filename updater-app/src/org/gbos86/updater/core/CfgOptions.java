package org.gbos86.updater.core;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.regex.Pattern;
import java.util.regex.PatternSyntaxException;

/**
 * The boot options (Settings > Experimental > Boot options): parses the root service's cfg-read answer, i.e. the "#@" tag lines of
 * gbos.cfg.default and gbos.cfg's current values (docs/superpowers/specs/2026-12-02-gbos-cfg-editor-design.md). The same grammar and
 * value checks as usb/sysupdate.sh (su_cfg_catalog, su_cfg_check); tools/test_cfg_editor.sh checks that both give the same verdicts.
 * The root service checks every value again before it writes anything: this copy only lets the screen explain a refusal early.
 */
public final class CfgOptions {
    private CfgOptions() {}

    private static final Pattern CHARSET = Pattern.compile("[A-Za-z0-9._+,/ %:-]*");
    private static final Pattern KEY = Pattern.compile("[A-Z][A-Z0-9_]*");

    public static final class Option {
        public String key, group = "", label = "", help = "", type = "", on, off, pattern = "", hint = "", def = "", device;
        public int max = 64;
        /** {value, label} pairs (#@values). */
        public final List<String[]> values = new ArrayList<>();
    }

    public static final class Parsed {
        public String source = "none", dmi = "";
        public final List<Option> options = new ArrayList<>();
        /** "KEY: reason" for each tag block that was left out. */
        public final List<String> skipped = new ArrayList<>();
        /** The values gbos.cfg sets (a key it does not set is absent). */
        public final Map<String, String> current = new HashMap<>();
        /** The values menu 1 kept in gbos.cfg.before-update ("saved KEY=value"), and the keys whose saved value is no longer allowed. */
        public final Map<String, String> saved = new HashMap<>();
        public final List<String> savedBad = new ArrayList<>();
    }

    /** The cfg-read (or cfg-write) answer: source=, dmi_product=, #@ lines, "cur KEY=value", "saved KEY=value", "saved_bad KEY" lines;
     *  other lines are ignored. */
    public static Parsed parse(String body) {
        Parsed p = new Parsed();
        Set<String> seen = new HashSet<>();
        Option o = null;
        String maxArg = "64";
        boolean badValue = false;
        for (String line : body.split("\n", -1)) {
            if (line.endsWith("\r")) line = line.substring(0, line.length() - 1);
            if (line.startsWith("source=")) { p.source = line.substring(7); continue; }
            if (line.startsWith("dmi_product=")) { p.dmi = line.substring(12); continue; }
            if (line.startsWith("cur ")) {
                int eq = line.indexOf('=');
                if (eq > 4) p.current.put(line.substring(4, eq), line.substring(eq + 1));
                continue;
            }
            if (line.startsWith("saved ")) {
                int eq = line.indexOf('=');
                if (eq > 6) p.saved.put(line.substring(6, eq), line.substring(eq + 1));
                continue;
            }
            if (line.startsWith("saved_bad ")) { p.savedBad.add(line.substring(10)); continue; }
            if (!line.startsWith("#@")) continue;
            String t = line.substring(2), n = t, a = "";
            int sp = t.indexOf(' ');
            if (sp >= 0) { n = t.substring(0, sp); a = t.substring(sp + 1); }
            a = a.replaceAll("[ \t]+$", "");
            if (n.equals("option")) {
                if (o != null) finish(p, seen, o, maxArg, badValue);
                o = new Option();
                o.key = a;
                maxArg = "64";
                badValue = false;
                continue;
            }
            if (o == null) continue;
            switch (n) {
                case "group": o.group = a; break;
                case "label": o.label = a; break;
                case "help": o.help = o.help.isEmpty() ? a : o.help + " " + a; break;
                case "type": o.type = a; break;
                case "on": o.on = a; break;
                case "off": o.off = a; break;
                case "default": o.def = a; break;
                case "pattern": o.pattern = a; break;
                case "max": maxArg = a; break;
                case "hint": o.hint = a; break;
                case "device": o.device = a; break;
                case "values":
                    if (a.isEmpty()) break;
                    for (String v : a.split(" \\| ", -1)) {
                        int eq = v.indexOf('=');
                        String val = eq >= 0 ? v.substring(0, eq) : v, lab = eq >= 0 ? v.substring(eq + 1) : v;
                        if (bad(val)) badValue = true;
                        o.values.add(new String[] {val, lab});
                    }
                    break;
                default: break;   // unknown tags are ignored (a newer gbos.cfg may have more)
            }
        }
        if (o != null) finish(p, seen, o, maxArg, badValue);
        return p;
    }

    private static boolean bad(String v) { return v.length() > 100 || !CHARSET.matcher(v).matches(); }

    private static void finish(Parsed p, Set<String> seen, Option o, String maxArg, boolean badValue) {
        String r = null;
        if (!KEY.matcher(o.key).matches() || o.key.length() > 41) r = "bad option name";
        else if (seen.contains(o.key)) r = "listed twice";
        else if (o.label.isEmpty()) r = "no #@label";
        else if (o.type.equals("switch")) { if (o.on == null || o.off == null) r = "a switch needs #@on and #@off"; }
        else if (o.type.equals("choice")) { if (o.values.isEmpty()) r = "a choice needs #@values"; }
        else if (o.type.equals("text")) { if (o.pattern.isEmpty()) r = "a text needs #@pattern"; }
        else r = "unknown #@type";
        if (r == null) {
            if (!maxArg.matches("[0-9]{1,9}") || Integer.parseInt(maxArg) < 1 || Integer.parseInt(maxArg) > 100) r = "bad #@max";
            else o.max = Integer.parseInt(maxArg);
        }
        if (r == null && ((o.on != null && bad(o.on)) || (o.off != null && bad(o.off)) || bad(o.def) || badValue))
            r = "a value has characters that are not allowed";
        seen.add(o.key);
        if (r == null && o.type.equals("text")) {
            try {
                Pattern.compile(o.pattern);
            } catch (PatternSyntaxException e) {
                r = "#@pattern does not compile";
            }
        }
        if (r == null) {
            String d = check(o, o.def);
            if (d != null) r = "#@default " + d;
        }
        if (r != null) p.skipped.add(o.key + ": " + r);
        else p.options.add(o);
    }

    /** null when the option allows v, else why not (same rules as sysupdate.sh su_cfg_check). */
    public static String check(Option o, String v) {
        if (!CHARSET.matcher(v).matches()) return "has characters that are not allowed";
        if (v.length() > 100) return "is longer than 100 characters";
        switch (o.type) {
            case "switch":
                return v.equals(o.on) || v.equals(o.off) ? null : "is not on or off";
            case "choice":
                for (String[] x : o.values) if (x[0].equals(v)) return null;
                return "is not one of its choices";
            case "text":
                if (v.isEmpty()) return null;
                if (v.length() > o.max) return "is too long";
                try {
                    return Pattern.matches(o.pattern, v) ? null : "is not in the expected form";
                } catch (PatternSyntaxException e) {
                    return "is not in the expected form";
                }
            default:
                return "has an unknown type";
        }
    }

    /** Whether the option belongs on this laptop (#@device is the exact DMI product name). */
    public static boolean shown(Option o, String dmi) { return o.device == null || o.device.equals(dmi); }

    /** The value gbos.cfg sets, else the option's #@default (what the boot scripts do when the key is absent). */
    public static String value(Parsed p, Option o) {
        String c = p.current.get(o.key);
        return c != null ? c : o.def;
    }

    /** What cfg-restore would change: KEY -> saved value for each option whose saved value differs from the one used now, in option order. */
    public static Map<String, String> restorable(Parsed p) {
        Map<String, String> r = new LinkedHashMap<>();
        for (Option o : p.options) {
            String s = p.saved.get(o.key);
            if (s != null && !s.equals(value(p, o))) r.put(o.key, s);
        }
        return r;
    }

    /** A value as the screen names it: a choice's label, On/Off for a switch, else the value itself ("(empty)" when empty). */
    public static String display(Option o, String v) {
        if (o.type.equals("switch")) {
            if (v.equals(o.on)) return "On";
            if (v.equals(o.off)) return "Off";
        }
        for (String[] x : o.values) if (x[0].equals(v)) return x[1];
        return v.isEmpty() ? "(empty)" : v;
    }

    /** The cfg-write request file: one KEY=value line per change. */
    public static String changesText(Map<String, String> changes) {
        StringBuilder sb = new StringBuilder();
        for (Map.Entry<String, String> e : changes.entrySet()) sb.append(e.getKey()).append('=').append(e.getValue()).append('\n');
        return sb.toString();
    }
}
