package gbos.localai;

import android.os.Binder;
import android.os.IBinder;
import android.os.Parcel;
import android.os.RemoteException;
import android.util.Log;

import java.net.HttpURLConnection;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

/** Text-embedding service (interface ITextEmbeddingService): answers embedding requests via OpenAI /v1/embeddings. */
final class EmbeddingBinder extends Binder {
    static final String DESC = "com.google.android.apps.aicore.aidl.ITextEmbeddingService";
    private static final String CANCEL_DESC = "com.google.android.apps.aicore.aidl.ICancellationCallback";
    private static final String RESULT_CB = "com.google.android.apps.aicore.aidl.ITextEmbeddingResultCallback";
    private static final String PREPARE_CB = "com.google.android.apps.aicore.aidl.IPrepareInferenceEngineCallback";
    private static final String TAG = Api.TAG;
    private static final int API_VERSION = 8;

    static final EmbeddingBinder INSTANCE = new EmbeddingBinder();
    private static final ExecutorService pool = Executors.newFixedThreadPool(2);

    private EmbeddingBinder() {}

    @Override
    protected boolean onTransact(int code, Parcel data, Parcel reply, int flags) throws RemoteException {
        if (code < FIRST_CALL_TRANSACTION || code > LAST_CALL_TRANSACTION) return super.onTransact(code, data, reply, flags);
        data.enforceInterface(DESC);
        try {
            switch (code) {
                case 2: { // runCancellableInference(TextEmbeddingRequest, ITextEmbeddingResultCallback) -> ICancellationCallback
                    Messages.EmbeddingRequest req = data.readInt() == 0 ? null : Messages.readEmbeddingRequest(data);
                    IBinder cb = data.readStrongBinder();
                    if (req == null || cb == null) throw new IllegalArgumentException("null embedding request or callback");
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
                    Log.w(TAG, "ITextEmbeddingService: unsupported transaction " + code);
                    reply.writeException(new UnsupportedOperationException("transaction " + code));
                    return true;
            }
        } catch (RuntimeException e) {
            Log.e(TAG, "ITextEmbeddingService transaction " + code + " failed", e);
            reply.writeException(new IllegalStateException(e.toString()));
            return true;
        }
    }

    private IBinder run(Messages.EmbeddingRequest req, IBinder cb) {
        final AtomicBoolean cancelled = new AtomicBoolean();
        final HttpURLConnection[] conn = new HttpURLConnection[1];
        final Config cfg = Settings.load();
        Log.i(TAG, "embedding: " + req.texts.size() + " chunk(s), taskType=" + req.taskType
                + ", reqDim=" + req.dimension + ", provider " + cfg.host() + " model " + cfg.model);
        pool.execute(() -> {
            long t0 = System.currentTimeMillis();
            try {
                List<float[]> vecs = Api.embed(req.texts, req.dimension, cfg, cancelled, conn);
                if (cancelled.get()) return;
                Log.i(TAG, "embedding done in " + (System.currentTimeMillis() - t0) + " ms ("
                        + vecs.size() + " x " + (vecs.isEmpty() ? 0 : vecs.get(0).length) + "d)");
                oneway(cb, RESULT_CB, 2, p -> {
                    p.writeInt(1);
                    Messages.writeEmbeddingResult(p, vecs);
                });
            } catch (Throwable t) {
                if (cancelled.get()) return;
                Log.e(TAG, "embedding failed after " + (System.currentTimeMillis() - t0) + " ms: " + t);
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
