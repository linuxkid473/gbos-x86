package org.gbos86.phonehub;

import android.database.Cursor;
import android.database.sqlite.SQLiteDatabase;
import android.os.IBinder;

import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.List;

/**
 * Root helper for usb/phonehub_fix.sh, run with app_process (Android has no sqlite3 binary):
 *   CLASSPATH=phonehub-tool.jar app_process /system/bin org.gbos86.phonehub.Main CMD ...
 *
 *   db DB query "SELECT ..."        print rows, tab separated, header first
 *   db DB file SCRIPT.sql           run the statements in ONE transaction (foreign keys on), roll back on a foreign-key
 *                                   violation, then print the integrity check
 *   db DB backup DEST.db            consistent copy (VACUUM INTO)
 *   restrict get USER NAME          print a user restriction
 *   restrict set USER NAME true|false
 *   pbfix IN OUT                    see PbFix
 *
 * The database is opened through Android's own SQLite, so it is WAL-safe while Play services has it open.
 * Adapted from thewraith420/gbos-waydroid (android/dbexec_app, android/userrestrict_app; MIT licence).
 */
public final class Main {
    private Main() {}

    public static void main(String[] a) throws Exception {
        if (a.length < 1) usage();
        switch (a[0]) {
            case "db": db(a); break;
            case "restrict": restrict(a); break;
            case "pbfix":
                if (a.length != 3) usage();
                System.out.println("pbfix: " + PbFix.run(a[1], a[2]) + " entries changed");
                break;
            default: usage();
        }
    }

    private static void usage() {
        System.err.println("usage: db DB query|file|backup ARG | restrict get|set USER NAME [true|false] | pbfix IN OUT");
        System.exit(2);
    }

    private static void db(String[] a) throws Exception {
        if (a.length != 4) usage();
        String mode = a[2];
        boolean ro = mode.equals("query");
        SQLiteDatabase db = SQLiteDatabase.openDatabase(a[1], null,
                ro ? SQLiteDatabase.OPEN_READONLY : SQLiteDatabase.OPEN_READWRITE);
        try {
            if (mode.equals("query")) {
                print(db.rawQuery(a[3], null));
            } else if (mode.equals("backup")) {
                db.execSQL("VACUUM INTO '" + a[3].replace("'", "''") + "'");
                System.out.println("backup written: " + a[3]);
            } else if (mode.equals("file")) {
                db.execSQL("PRAGMA foreign_keys=ON");
                List<String> stmts = splitSql(new String(Files.readAllBytes(Paths.get(a[3])), "UTF-8"));
                db.beginTransaction();
                try {
                    for (String st : stmts) db.execSQL(st);
                    Cursor c = db.rawQuery("PRAGMA foreign_key_check", null);
                    boolean bad = c.getCount() > 0;
                    if (bad) {
                        print(c);
                        System.out.println("FOREIGN KEY VIOLATIONS: rolled back");
                    } else {
                        c.close();
                        db.setTransactionSuccessful();
                        System.out.println("committed " + stmts.size() + " statements");
                    }
                } finally {
                    db.endTransaction();
                }
                print(db.rawQuery("PRAGMA integrity_check", null));
            } else {
                usage();
            }
        } finally {
            db.close();
        }
    }

    /** Statements end with ";" at a line end; lines starting with "--" are comments. */
    static List<String> splitSql(String text) {
        StringBuilder sb = new StringBuilder();
        for (String line : text.split("\n")) if (!line.trim().startsWith("--")) sb.append(line).append('\n');
        List<String> out = new ArrayList<>();
        for (String st : sb.toString().split(";\\s*\\n")) {
            st = st.trim();
            if (st.endsWith(";")) st = st.substring(0, st.length() - 1).trim();
            if (!st.isEmpty()) out.add(st);
        }
        return out;
    }

    private static void print(Cursor c) {
        String[] n = c.getColumnNames();
        System.out.println(String.join("\t", n));
        while (c.moveToNext()) {
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < n.length; i++) {
                if (i > 0) sb.append('\t');
                sb.append(c.getType(i) == Cursor.FIELD_TYPE_BLOB ? "<blob>" : c.getString(i));
            }
            System.out.println(sb);
        }
        c.close();
    }

    private static void restrict(String[] a) throws Exception {
        if (a.length < 4) usage();
        Class<?> sm = Class.forName("android.os.ServiceManager");
        IBinder b = (IBinder) sm.getMethod("getService", String.class).invoke(null, "user");
        Object um = Class.forName("android.os.IUserManager$Stub").getMethod("asInterface", IBinder.class).invoke(null, b);
        int user = Integer.parseInt(a[2]);
        if (a[1].equals("get")) {
            Object v = um.getClass().getMethod("hasUserRestriction", String.class, int.class).invoke(um, a[3], user);
            System.out.println(a[3] + " user " + user + " = " + v);
        } else if (a[1].equals("set") && a.length == 5) {
            um.getClass().getMethod("setUserRestriction", String.class, boolean.class, int.class)
                    .invoke(um, a[3], Boolean.parseBoolean(a[4]), user);
            System.out.println("set " + a[3] + "=" + a[4] + " for user " + user);
        } else {
            usage();
        }
    }
}
