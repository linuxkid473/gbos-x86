package gbos.localai;

import android.os.Binder;
import android.os.IBinder;
import android.os.Parcel;
import android.os.RemoteException;
import android.util.Log;

import java.net.HttpURLConnection;
import java.util.Collections;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

/** Gboard Writing Tools / Magic Rewrite service (IMagicRewriteService). */
final class MagicRewriteBinder extends Binder {
    static final String DESC = "com.google.android.apps.aicore.aidl.IMagicRewriteService";
    private static final String CANCEL_DESC = "com.google.android.apps.aicore.aidl.ICancellationCallback";
    private static final String RESULT_CB = "com.google.android.apps.aicore.aidl.IMagicRewriteResultCallback";
    private static final String PREPARE_CB = "com.google.android.apps.aicore.aidl.IPrepareInferenceEngineCallback";
    private static final String TAG = Api.TAG;
    private static final int API_VERSION = 8;

    static final MagicRewriteBinder INSTANCE = new MagicRewriteBinder();
    private static final ExecutorService pool = Executors.newFixedThreadPool(2);

    private MagicRewriteBinder() {}

    @Override
    protected boolean onTransact(int code, Parcel data, Parcel reply, int flags) throws RemoteException {
        if (code < FIRST_CALL_TRANSACTION || code > LAST_CALL_TRANSACTION) return super.onTransact(code, data, reply, flags);
        data.enforceInterface(DESC);
        try {
            switch (code) {
                case 2: { // runCancellableInference(MagicRewriteRequest, IMagicRewriteResultCallback) -> ICancellationCallback
                    Messages.RewriteRequest req = data.readInt() == 0 ? null : Messages.readRewriteRequest(data);
                    IBinder cb = data.readStrongBinder();
                    if (req == null || cb == null) throw new IllegalArgumentException("null rewrite request or callback");
                    IBinder cancel = run(req, cb);
                    reply.writeNoException();
                    reply.writeStrongBinder(cancel);
                    return true;
                }
                case 3: // getApiVersion()
                    reply.writeNoException();
                    reply.writeInt(API_VERSION);
                    return true;
                case 4: { // prepareInferenceEngine(IPrepareInferenceEngineCallback)
                    IBinder cb = data.readStrongBinder();
                    final AtomicBoolean cancelled = new AtomicBoolean();
                    pool.execute(() -> {
                        if (cancelled.get() || cb == null) return;
                        oneway(cb, PREPARE_CB, 2, null);
                    });
                    reply.writeNoException();
                    reply.writeStrongBinder(cancelBinder(cancelled, null));
                    return true;
                }
                default:
                    Log.w(TAG, "IMagicRewriteService: unsupported transaction " + code);
                    reply.writeException(new UnsupportedOperationException("transaction " + code));
                    return true;
            }
        } catch (RuntimeException e) {
            Log.e(TAG, "IMagicRewriteService transaction " + code + " failed", e);
            reply.writeException(new IllegalStateException(e.toString()));
            return true;
        }
    }

    private static String tonePrompt(int tone, String custom) {
        if (custom != null && !custom.isEmpty()) return custom;
        switch (tone) {
            case 1: return "Rephrase this clearly while keeping the same meaning.";
            case 2: return "Rewrite this in a playful Shakespearean style.";
            case 3: return "Rewrite this in a relaxed, casual tone.";
            case 4: return "Rewrite this in a formal tone.";
            case 5: return "Rewrite this to be shorter and more concise.";
            case 6: return "Rewrite this in an enthusiastic, excited tone.";
            case 7: return "Rewrite this in a lyrical, poetic style.";
            case 8: return "Rewrite this in a polished, professional tone.";
            case 9: return "Rewrite this in a warm, friendly tone.";
            case 10: return "Elaborate on this with a bit more helpful detail.";
            case 11: return "Rewrite this naturally with a few fitting emojis.";
            default: return "Proofread and improve clarity while preserving the meaning.";
        }
    }

    private IBinder run(Messages.RewriteRequest r, IBinder cb) {
        final AtomicBoolean cancelled = new AtomicBoolean();
        final HttpURLConnection[] conn = new HttpURLConnection[1];
        final Config cfg = Settings.load();
        Log.i(TAG, "magic-rewrite: len=" + r.text.length() + " tone=" + r.tone + " provider " + cfg.host());
        pool.execute(() -> {
            long t0 = System.currentTimeMillis();
            try {
                Messages.Request llm = new Messages.Request();
                llm.maxTokens = 512;
                llm.temperature = 0.4f;
                Messages.Msg sys = new Messages.Msg();
                sys.role = Messages.ROLE_SYSTEM;
                sys.text = tonePrompt(r.tone, r.instruction) + " Return ONLY the rewritten text with no quotes or commentary.";
                Messages.Msg usr = new Messages.Msg();
                usr.role = Messages.ROLE_USER;
                usr.text = r.text;
                llm.messages.add(sys);
                llm.messages.add(usr);

                String out = Api.chat(llm, cfg, cancelled, conn);
                if (cancelled.get()) return;
                Log.i(TAG, "magic-rewrite done in " + (System.currentTimeMillis() - t0) + " ms");
                oneway(cb, RESULT_CB, 2, p -> {
                    p.writeInt(1);
                    Messages.writeRewriteResult(p, Collections.singletonList(out), r.tone);
                });
            } catch (Throwable t) {
                if (cancelled.get()) return;
                Log.e(TAG, "magic-rewrite failed: " + t);
                oneway(cb, RESULT_CB, 3, p -> p.writeInt(LlmBinder.errorCode(t)));
            }
        });
        return cancelBinder(cancelled, conn);
    }

    private interface Writer { void write(Parcel p); }

    private static void oneway(IBinder cb, String desc, int code, Writer w) {
        Parcel d = Parcel.obtain();
        try {
            d.writeInterfaceToken(desc);
            if (w != null) w.write(d);
            cb.transact(code, d, null, IBinder.FLAG_ONEWAY);
        } catch (RemoteException e) {
            Log.w(TAG, "callback " + desc + "#" + code + " failed: " + e);
        } finally {
            d.recycle();
        }
    }

    private static IBinder cancelBinder(AtomicBoolean cancelled, HttpURLConnection[] conn) {
        return new Binder() {
            @Override
            protected boolean onTransact(int code, Parcel data, Parcel reply, int flags) throws RemoteException {
                if (code < FIRST_CALL_TRANSACTION || code > LAST_CALL_TRANSACTION) return super.onTransact(code, data, reply, flags);
                data.enforceInterface(CANCEL_DESC);
                if (code == 2) {
                    cancelled.set(true);
                    if (conn != null && conn[0] != null) conn[0].disconnect();
                }
                if (reply != null) reply.writeNoException();
                return true;
            }
        };
    }
}
