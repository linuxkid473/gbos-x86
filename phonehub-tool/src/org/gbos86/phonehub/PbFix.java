package org.gbos86.phonehub;

import java.nio.file.Files;
import java.nio.file.Paths;

/**
 * Switch Quick Access (key 9) and App Cast (key 10) on in Play services' MultideviceSettings.pb: each preference is the
 * 6-byte entry 1a 04 08 KEY 10 STATE, with STATE 2 = off, 1 = on. Writes OUT only when something changed (so the
 * caller can compare) and returns the number of entries changed. No Android classes: tested on the host.
 * From thewraith420/gbos-waydroid host/phonehub/gb-userfixes.sh step 4 (MIT licence).
 */
final class PbFix {
    private PbFix() {}

    static byte[] patch(byte[] d, int[] count) {
        byte[] out = d.clone();
        int n = 0;
        for (int i = 0; i + 6 <= out.length; i++) {
            if (out[i] == 0x1a && out[i + 1] == 0x04 && out[i + 2] == 0x08
                    && (out[i + 3] == 9 || out[i + 3] == 10) && out[i + 4] == 0x10 && out[i + 5] == 0x02) {
                out[i + 5] = 0x01;
                n++;
                i += 5;
            }
        }
        count[0] = n;
        return out;
    }

    /** Host tests: java -cp CLASSES org.gbos86.phonehub.PbFix IN OUT. */
    public static void main(String[] a) throws Exception {
        System.out.println("pbfix: " + run(a[0], a[1]) + " entries changed");
    }

    static int run(String in, String outPath) throws Exception {
        int[] n = new int[1];
        byte[] out = patch(Files.readAllBytes(Paths.get(in)), n);
        if (n[0] > 0) Files.write(Paths.get(outPath), out);
        return n[0];
    }
}
