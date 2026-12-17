package dev.alexstoica.notifications;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.Executors;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.TimeUnit;

import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMethodCodec;

public final class NotificationProvider extends ContentProvider {
    private static final ExecutorService calls = Executors.newSingleThreadExecutor();

    @Override public boolean onCreate() { return true; }

    @Override public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        if (!"/call".equals(uri.getPath()) || !"rw".equals(mode)) throw new FileNotFoundException();
        try {
            var pair = ParcelFileDescriptor.createSocketPair();
            calls.execute(() -> serve(pair[0]));
            return pair[1];
        } catch (IOException e) {
            throw new FileNotFoundException(e.toString());
        }
    }

    private void serve(ParcelFileDescriptor socket) {
        try (ParcelFileDescriptor fd = socket;
             DataInputStream in = new DataInputStream(new ParcelFileDescriptor.AutoCloseInputStream(fd.dup()));
             DataOutputStream out = new DataOutputStream(new ParcelFileDescriptor.AutoCloseOutputStream(fd.dup()))) {
            byte[] request = new byte[in.readInt()];
            in.readFully(request);
            var results = new ArrayBlockingQueue<ByteBuffer>(1);
            NotificationBridge.dispatch(getContext(), request, new MethodChannel.Result() {
                public void success(Object value) {
                    results.offer(StandardMethodCodec.INSTANCE.encodeSuccessEnvelope(value));
                }
                public void error(String code, String message, Object details) {
                    results.offer(StandardMethodCodec.INSTANCE.encodeErrorEnvelope(code, message, details));
                }
                public void notImplemented() {
                    results.offer(NotificationBridge.error(new IOException("Unsupported notification operation")));
                }
            });
            ByteBuffer reply = results.poll(25, TimeUnit.SECONDS);
            if (reply == null) reply = NotificationBridge.error(new java.net.SocketTimeoutException());
            reply.flip();
            byte[] response = new byte[reply.remaining()];
            reply.get(response);
            out.writeInt(response.length);
            out.write(response);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        } catch (IOException e) {
            android.util.Log.w("FletNotifications", "Worker disconnected", e);
        }
    }

    @Override public Cursor query(Uri uri, String[] p, String s, String[] args, String order) { return null; }
    @Override public String getType(Uri uri) { return null; }
    @Override public Uri insert(Uri uri, ContentValues v) { throw new UnsupportedOperationException(); }
    @Override public int delete(Uri uri, String s, String[] args) { throw new UnsupportedOperationException(); }
    @Override public int update(Uri uri, ContentValues v, String s, String[] args) { throw new UnsupportedOperationException(); }
}
