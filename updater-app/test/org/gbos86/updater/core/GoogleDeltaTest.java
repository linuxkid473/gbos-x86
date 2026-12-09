package org.gbos86.updater.core;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;

/**
 * Tests of GoogleDelta (tools/test_google_delta.sh runs it).
 *   list DIR          the signed delta list: DIR holds key.mod and list.good / list.* files signed by the script
 *   e2e G PKG LINES WORK SYSUPDATE   applies Google's real delta PKG to the installed set G (super.img, super.layout, installer/ota)
 *                     through usb/sysupdate.sh super-part and ota_extractor, and checks the result against the feed lines LINES
 */
public final class GoogleDeltaTest {
    static int failed;

    static void check(String what, boolean ok, String detail) {
        System.out.println((ok ? "ok   " : "FAIL ") + what + (ok || detail == null ? "" : " (" + detail + ")"));
        if (!ok) failed++;
    }

    static String refusal(byte[] file, String mod) {
        try {
            GoogleDelta.parseSigned(file, mod);
            return null;
        } catch (Feed.FeedException e) {
            return e.getMessage();
        }
    }

    static void list(File d) throws Exception {
        String mod = new String(Files.readAllBytes(new File(d, "key.mod").toPath()), StandardCharsets.US_ASCII).trim();
        GoogleDelta g = GoogleDelta.parseSigned(Files.readAllBytes(new File(d, "list.good").toPath()), mod);
        check("delta list parsed", g.to == 17068098 && g.offers.size() == 2, null);
        GoogleDelta.Offer o = g.find(16833189, 17068098);
        check("delta found for the installed build", o != null && o.size == 120516481
                && o.url.equals("https://ota.googlezip.net/packages/ota-api/package/5905045eb21d0f4581cf6cd344534f141a3a9b55.zip"), null);
        check("no delta from another build", g.find(16000001, 17068098) == null, null);
        check("no delta to another build", g.find(16833189, 17068099) == null, null);
        String[][] bad = {
            {"list.otherkey", "signature is wrong"}, {"list.badurl", "bad delta line"}, {"list.unknown", "unknown line"},
            {"list.badend", "end count"}, {"list.twice", "twice"}, {"list.noto", "names no build"}, {"list.header", "not a gbOS86 Google delta list"},
        };
        for (String[] b : bad) {
            String why = refusal(Files.readAllBytes(new File(d, b[0]).toPath()), mod);
            check("refused: " + b[0], why != null && why.contains(b[1]), why);
        }
        byte[] good = Files.readAllBytes(new File(d, "list.good").toPath());
        good[20] ^= 1;
        String why = refusal(good, mod);
        check("refused: one changed byte", why != null && why.contains("signature is wrong"), why);
    }

    static Feed feed(File lines) throws Exception {
        String set = "5c2b8a9f7d4e3a1b0c9d8e7f6a5b4c3d2e1f0a9b8c7d6e5f4a3b2c1d0e9f8a7b";
        StringBuilder sb = new StringBuilder();
        sb.append("gbos86-update-feed 1\nseq 4242\nset ").append(set).append("\nname gbos86-update-000000004242-").append(set, 0, 12)
          .append("\ncommit 1234567890123456789012345678901234567890\ngoogle_build 17068098\ncreated 2026-12-06T12:00:00Z\n")
          .append("url https://github.com/test/repo/releases/download/sysupdate-4242/\nasset full x-full.tar 10 ").append(set)
          .append("\nasset manifest x.manifest 10 ").append(set)
          .append("\ngoogle_zip https://dl.google.com/device/recovery/lapis-user/17068098/recovery.zip\n");
        for (String l : new String(Files.readAllBytes(lines.toPath()), StandardCharsets.US_ASCII).split("\n")) if (!l.isEmpty()) sb.append(l).append('\n');
        int n = sb.toString().split("\n").length;
        sb.append("end ").append(n).append('\n');
        return Feed.parse(sb.toString());
    }

    /** usb/sysupdate.sh super-part, as the root service runs it (here as the test's user). */
    static GoogleDelta.PartSource shellParts(File sysupdate, File g, boolean[] runtimeAsked) {
        return (name, bytes, dir) -> {
            List<String> cmd = new ArrayList<>();
            File out = new File(dir, name + ".img");
            cmd.add("sh"); cmd.add(sysupdate.getPath()); cmd.add("super-part"); cmd.add(g.getPath()); cmd.add(name); cmd.add(String.valueOf(bytes));
            cmd.add(out.getPath());
            if (!runtimeAsked[0]) { cmd.add(new File(dir, "ota").getPath()); runtimeAsked[0] = true; }
            Process p = new ProcessBuilder(cmd).redirectErrorStream(true).start();
            byte[] log = readAll(p.getInputStream());
            try { if (p.waitFor() != 0) throw new IOException("super-part " + name + ": " + new String(log, StandardCharsets.UTF_8)); }
            catch (InterruptedException e) { throw new IOException(e); }
            return out;
        };
    }

    static byte[] readAll(java.io.InputStream in) throws IOException {
        java.io.ByteArrayOutputStream b = new java.io.ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        while ((n = in.read(buf)) > 0) b.write(buf, 0, n);
        return b.toByteArray();
    }

    static void e2e(File g, File pkg, File lines, File work, File sysupdate) throws Exception {
        Feed f = feed(lines);
        GoogleDelta.Payload pl = GoogleDelta.readPayload(pkg);
        GoogleDelta.PartInfo sys = pl.parts.get("system");
        check("payload manifest read", sys != null && sys.oldSize > 0 && sys.newSize == f.googleParts.get(0).bytes
                && f.googleParts.get(0).sha256.equals(sys.newSha), null);

        // a source that is not the delta's: refused before ota_extractor runs, nothing left behind
        File w1 = new File(work, "wrong");
        w1.mkdirs();
        File out1 = new File(w1, "super.img");
        String why = null;
        try {
            GoogleDelta.buildSuper(pkg, f, (name, bytes, dir) -> {
                File o = new File(dir, name + ".img");
                try (FileOutputStream fo = new FileOutputStream(o)) { fo.getChannel().truncate(0); fo.getChannel().position(bytes - 1); fo.write(1); }
                return o;
            }, (a, b, c, d, e, x) -> { throw new IOException("the runner must not run"); }, w1, out1, null, null);
        } catch (IOException e) {
            why = e.getMessage();
        }
        check("wrong source refused", why != null && why.contains("is not the Google build this delta was made for"), why);
        check("nothing left after a refusal", !out1.exists() && !new File(w1, "in").exists(), null);

        // the real thing
        File w2 = new File(work, "real");
        w2.mkdirs();
        File out2 = new File(w2, "super.img");
        boolean[] rt = {false};
        File runtime = new File(new File(w2, "in"), "ota");
        long t0 = System.currentTimeMillis();
        final String[] last = {""};
        GoogleDelta.buildSuper(pkg, f, shellParts(sysupdate, g, rt), new GoogleDelta.Extractor(runtime), w2, out2,
                (phase, done, total) -> { if (!phase.equals(last[0])) { System.out.println("  " + phase); last[0] = phase; } }, null);
        long secs = (System.currentTimeMillis() - t0) / 1000;
        check("super.img built from the delta (" + secs + " s)", out2.length() == f.googleSuper.bytes, null);
        String sha = Util.sha256Hex(out2, null);
        check("super.img equals the new build's (sha256 " + sha.substring(0, 16) + ")", sha.equals(f.googleSuper.sha256), sha);
        check("work files removed", !new File(w2, "in").exists() && !new File(w2, "out").exists(), null);
        out2.delete();
    }

    public static void main(String[] a) throws Exception {
        if (a[0].equals("list")) list(new File(a[1]));
        else e2e(new File(a[1]), new File(a[2]), new File(a[3]), new File(a[4]), new File(a[5]));
        System.out.println(failed == 0 ? "GOOGLE_DELTA_JAVA_PASS" : "GOOGLE_DELTA_JAVA_FAIL");
        System.exit(failed == 0 ? 0 : 1);
    }
}
