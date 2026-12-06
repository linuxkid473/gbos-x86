package org.gbos86.keytest;

import android.app.Activity;
import android.app.KeyguardManager;
import android.content.Intent;
import android.hardware.biometrics.BiometricManager;
import android.hardware.biometrics.BiometricPrompt;
import android.os.Bundle;
import android.os.CancellationSignal;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.security.keystore.UserNotAuthenticatedException;
import android.util.Log;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.security.KeyStore;

import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;

/**
 * Checks that Keystore keys bound to the lock-screen credential work with soft_gk's auth tokens and the
 * software KeyMint (README "Auth-bound keystore keys"). Two keys, both AES-GCM, both need the PIN/password:
 *   A "timed":   usable for 30 s after any unlock or credential check (keystore2 matches the token's SID).
 *   B "per-use": usable only for the one operation the credential check signs (token challenge = operation id).
 * Every result goes to the screen and to logcat with the tag gbos-keytest (the stick's logcat.txt).
 */
public class MainActivity extends Activity {
    static final String TAG = "gbos-keytest";
    static final int REQ_CONFIRM = 1;
    TextView out;
    int pass, fail;

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        LinearLayout l = new LinearLayout(this);
        l.setOrientation(LinearLayout.VERTICAL);
        l.setPadding(48, 48, 48, 48);
        Button run = new Button(this);
        run.setText("Run key test");
        run.setOnClickListener(v -> start());
        out = new TextView(this);
        out.setTextIsSelectable(true);
        l.addView(run);
        l.addView(out);
        setContentView(l);
        say("Needs a screen-lock PIN or password. Tap Run, then enter it when asked (twice).");
    }

    void say(String m) {
        Log.i(TAG, m);
        out.append(m + "\n");
    }

    void result(String test, boolean ok, String why) {
        if (ok) pass++; else fail++;
        say((ok ? "PASS " : "FAIL ") + test + (why == null ? "" : ": " + why));
    }

    static SecretKey key(String alias, int timeoutSeconds) throws Exception {
        KeyStore ks = KeyStore.getInstance("AndroidKeyStore");
        ks.load(null);
        ks.deleteEntry(alias);
        KeyGenerator g = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
        g.init(new KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setUserAuthenticationRequired(true)
                .setUserAuthenticationParameters(timeoutSeconds, KeyProperties.AUTH_DEVICE_CREDENTIAL)
                .build());
        return g.generateKey();
    }

    static Cipher cipher(SecretKey k) throws Exception {
        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.ENCRYPT_MODE, k);
        return c;
    }

    SecretKey timed;
    boolean confirmed;

    void start() {
        pass = fail = 0;
        out.setText("");
        KeyguardManager km = getSystemService(KeyguardManager.class);
        say("secure lock screen: " + km.isDeviceSecure() + ", credential check: "
                + getSystemService(BiometricManager.class).canAuthenticate(BiometricManager.Authenticators.DEVICE_CREDENTIAL));
        if (!km.isDeviceSecure()) { result("setup", false, "no PIN/password set"); return; }
        try {
            timed = key("gbos-keytest-timed", 30);
            say("key A made (30 s, credential)");
        } catch (Exception e) { result("A make", false, e.toString()); Log.w(TAG, e); return; }
        confirmed = false;
        timedUse();
    }

    /** Key A: works now if the screen was unlocked in the last 30 s, else ask for the credential and try once more. */
    void timedUse() {
        try {
            cipher(timed).doFinal("gbos".getBytes());
            result("A timed key " + (confirmed ? "after the credential check" : "(unlocked in the last 30 s)"), true, null);
            perUse();
        } catch (UserNotAuthenticatedException e) {
            if (confirmed) { result("A timed key", false, "still not authenticated after the credential check"); perUse(); return; }
            say("A: not authenticated yet (expected), asking for the credential");
            Intent i = getSystemService(KeyguardManager.class).createConfirmDeviceCredentialIntent("gbOS86 key test", "Key A (30 s)");
            startActivityForResult(i, REQ_CONFIRM);
        } catch (Exception e) {
            result("A timed key", false, e.toString());
            Log.w(TAG, e);
            perUse();
        }
    }

    @Override protected void onActivityResult(int req, int res, Intent data) {
        if (req != REQ_CONFIRM) return;
        if (res != RESULT_OK) { result("A credential check", false, "cancelled"); perUse(); return; }
        confirmed = true;
        timedUse();
    }

    /** Key B: per operation. The prompt's credential check must sign this cipher's operation id. */
    void perUse() {
        final Cipher c;
        try {
            c = cipher(key("gbos-keytest-peruse", 0));
            say("key B made (per use, credential)");
        } catch (Exception e) { result("B make/init", false, e.toString()); Log.w(TAG, e); done(); return; }
        BiometricPrompt p = new BiometricPrompt.Builder(this).setTitle("gbOS86 key test").setSubtitle("Key B (per use)")
                .setAllowedAuthenticators(BiometricManager.Authenticators.DEVICE_CREDENTIAL).build();
        p.authenticate(new BiometricPrompt.CryptoObject(c), new CancellationSignal(), getMainExecutor(),
                new BiometricPrompt.AuthenticationCallback() {
                    @Override public void onAuthenticationSucceeded(BiometricPrompt.AuthenticationResult r) {
                        try {
                            r.getCryptoObject().getCipher().doFinal("gbos".getBytes());
                            result("B per-use key", true, null);
                        } catch (Exception e) { result("B per-use key", false, e.toString()); Log.w(TAG, e); }
                        done();
                    }
                    @Override public void onAuthenticationError(int code, CharSequence msg) {
                        result("B prompt", false, "error " + code + " " + msg);
                        done();
                    }
                });
    }

    void done() {
        say("RESULT " + (fail == 0 ? "KEYTEST_PASS" : "KEYTEST_FAIL") + " (" + pass + " pass, " + fail + " fail)");
    }
}
