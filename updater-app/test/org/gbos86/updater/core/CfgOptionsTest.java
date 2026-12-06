package org.gbos86.updater.core;

import java.io.PrintWriter;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.Map;
import java.util.Set;

/**
 * Plain-Java tests of the boot options parser (CfgOptions), run by tools/test_cfg_editor.sh with three arguments: the cfg-read answer
 * for the test fixture, the cfg-read answer for usb/gbos.cfg, and a file to write "KEY<TAB>value<TAB>ok|refused" lines into (the shell
 * side then checks that cfg-write gives the same verdict for every line). Prints CFG_OPTIONS_TEST_PASS.
 */
public class CfgOptionsTest {
    static int fails = 0;

    static void check(String m, boolean c) {
        System.out.println((c ? "ok - " : "FAIL: ") + m);
        if (!c) fails++;
    }

    static String read(String path) throws Exception {
        return new String(Files.readAllBytes(Paths.get(path)), StandardCharsets.UTF_8);
    }

    static CfgOptions.Option find(CfgOptions.Parsed p, String key) {
        for (CfgOptions.Option o : p.options) if (o.key.equals(key)) return o;
        throw new IllegalStateException("no option " + key);
    }

    static String repeat(char c, int n) {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < n; i++) sb.append(c);
        return sb.toString();
    }

    static Set<String> probes(CfgOptions.Option o) {
        Set<String> s = new LinkedHashSet<>();
        if (o.values != null) for (String[] v : o.values) s.add(v[0]);
        if (o.on != null) s.add(o.on);
        if (o.off != null) s.add(o.off);
        s.add(o.def);
        for (String x : new String[] {"60%", "2", "a b", "$(id)", "", "auto", "Surface Laptop 7", "2.4G Receiver, USB Mouse", repeat('A', 41)}) s.add(x);
        return s;
    }

    public static void main(String[] a) throws Exception {
        String fx = read(a[0]);
        CfgOptions.Parsed p = CfgOptions.parse(fx);
        check("fixture: 3 options, BROKEN and BADPAT skipped", p.options.size() == 3 && p.skipped.size() == 2
                && p.skipped.get(0).startsWith("BROKEN") && "BADPAT: #@pattern does not compile".equals(p.skipped.get(1)));
        check("fixture: source and dmi_product", "gbos.cfg.default".equals(p.source) && "Latitude 7320 Detachable".equals(p.dmi));
        check("fixture: current values", "Old Name".equals(p.current.get("DEVICE_MODEL")) && "0".equals(p.current.get("CPU_PERFORMANCE"))
                && !p.current.containsKey("ZRAM"));
        check("fixture: lines that are not part of the answer are ignored",
                CfgOptions.parse("sysupdate: boot options changed\n" + fx).options.size() == 3);
        CfgOptions.Option z = find(p, "ZRAM"), c = find(p, "CPU_PERFORMANCE"), d = find(p, "DEVICE_MODEL");
        check("fixture: value() falls back to #@default", "0".equals(CfgOptions.value(p, z)) && "Old Name".equals(CfgOptions.value(p, d)));
        check("fixture: #@help lines are joined", "Keeps more apps open. Costs some CPU.".equals(z.help));
        check("fixture: #@values parsed", z.values.size() == 3 && "75%".equals(z.values.get(2)[0]) && "Most".equals(z.values.get(2)[1]));
        check("fixture: group, label, hint, max", "Memory".equals(z.group) && "Device name".equals(d.label)
                && "e.g. Surface Laptop 7".equals(d.hint) && d.max == 40);
        check("check accepts listed values", CfgOptions.check(z, "75%") == null && CfgOptions.check(c, "1") == null
                && CfgOptions.check(d, "Surface Laptop 7") == null && CfgOptions.check(d, "") == null && CfgOptions.check(d, "auto") == null);
        for (String bad : new String[] {"$(id)", "`id`", "a;b", "a\"b", "~/x", repeat('0', 101), "-bad", repeat('A', 41)})
            check("check refuses " + (bad.length() > 20 ? bad.length() + " characters" : bad), CfgOptions.check(d, bad) != null);
        CfgOptions.Parsed s = CfgOptions.parse(fx + "saved ZRAM=75%\nsaved CPU_PERFORMANCE=0\nsaved DEVICE_MODEL=My PC\nsaved_bad FOO\n");
        check("saved and saved_bad lines", "75%".equals(s.saved.get("ZRAM")) && s.saved.size() == 3 && s.savedBad.size() == 1
                && "FOO".equals(s.savedBad.get(0)) && p.saved.isEmpty() && p.savedBad.isEmpty());
        Map<String, String> rs = CfgOptions.restorable(s);
        check("restorable: only the saved values that differ from what is used now, in option order",
                rs.size() == 2 && "75%".equals(rs.get("ZRAM")) && "My PC".equals(rs.get("DEVICE_MODEL")) && !rs.containsKey("CPU_PERFORMANCE")
                && "ZRAM".equals(rs.keySet().iterator().next()));
        check("restorable: a saved key that is not an option is ignored",
                CfgOptions.restorable(CfgOptions.parse(fx + "saved NOPE=1\n")).isEmpty());
        check("display: a choice shows its label, a switch On/Off, a text its value, empty as (empty)",
                "Most".equals(CfgOptions.display(z, "75%")) && "On".equals(CfgOptions.display(c, "1")) && "Off".equals(CfgOptions.display(c, "0"))
                && "My PC".equals(CfgOptions.display(d, "My PC")) && "(empty)".equals(CfgOptions.display(d, "")));
        check("check refuses 60% for ZRAM", CfgOptions.check(z, "60%") != null);
        check("check refuses 2 for a switch", CfgOptions.check(c, "2") != null);

        CfgOptions.Parsed r = CfgOptions.parse(read(a[1]));
        check("usb/gbos.cfg: 18 options, none skipped", r.options.size() == 18 && r.skipped.isEmpty());
        CfgOptions.Option tm = find(r, "TABLET_MODE");
        check("shown: Latitude 7320 options only on that laptop", CfgOptions.shown(tm, "Latitude 7320 Detachable")
                && !CfgOptions.shown(tm, "Other") && CfgOptions.shown(find(r, "ZRAM"), "Other"));
        check("usb/gbos.cfg: RESOLUTION's first choice is the empty value", "".equals(find(r, "RESOLUTION").values.get(0)[0])
                && "Normal".equals(find(r, "RESOLUTION").values.get(0)[1]));
        Map<String, String> ch = new LinkedHashMap<>();
        ch.put("ZRAM", "1");
        ch.put("DEVICE_MODEL", "My PC");
        check("changesText: KEY=value lines in order", "ZRAM=1\nDEVICE_MODEL=My PC\n".equals(CfgOptions.changesText(ch)));

        try (PrintWriter w = new PrintWriter(a[2], "UTF-8")) {
            for (CfgOptions.Option o : r.options)
                for (String v : probes(o)) w.print(o.key + "\t" + v + "\t" + (CfgOptions.check(o, v) == null ? "ok" : "refused") + "\n");
        }
        System.out.println(fails == 0 ? "CFG_OPTIONS_TEST_PASS" : fails + " FAILED");
        System.exit(fails == 0 ? 0 : 1);
    }
}
