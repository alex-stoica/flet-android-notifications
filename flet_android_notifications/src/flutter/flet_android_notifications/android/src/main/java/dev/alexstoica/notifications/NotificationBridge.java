package dev.alexstoica.notifications;

import android.app.Notification;
import android.app.NotificationManager;
import android.content.Context;
import android.os.Build;
import android.service.notification.StatusBarNotification;
import java.util.HashMap;
import android.content.SharedPreferences;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelFileDescriptor;

import com.dexterous.flutterlocalnotifications.FlutterLocalNotificationsPlugin;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMethodCodec;

public final class NotificationBridge implements FlutterPlugin {
    private static final String CHANNEL = "dexterous.com/flutter/local_notifications";
    private static final Handler main = new Handler(Looper.getMainLooper());
    private static final ExecutorService io = Executors.newSingleThreadExecutor();
    private static final ArrayList<NotificationBridge> engines = new ArrayList<>();
    private static final StandardMethodCodec codec = StandardMethodCodec.INSTANCE;
    private static FlutterEngine cold;
    private static final Runnable release = () -> {
        if (cold != null) cold.destroy();
        cold = null;
    };
    private FlutterEngine engine;
    private MethodChannel events;
    private SharedPreferences schedules;
    private NotificationManager manager;
    private final SharedPreferences.OnSharedPreferenceChangeListener observer =
        (prefs, key) -> changed();

    private Object snapshot() {
        if (Build.VERSION.SDK_INT < 23 || manager == null) return null;
        try {
            var rows = new ArrayList<HashMap<String, Object>>();
            for (StatusBarNotification item : manager.getActiveNotifications()) {
                var extras = item.getNotification().extras;
                var row = new HashMap<String, Object>();
                row.put("id", item.getId());
                row.put("tag", item.getTag());
                row.put("title", extras.getCharSequence(Notification.EXTRA_TITLE, "").toString());
                row.put("body", extras.getCharSequence(Notification.EXTRA_TEXT, "").toString());
                rows.add(row);
            }
            return rows;
        } catch (RuntimeException unavailable) {
            return null;
        }
    }

    private static void changed() {
        for (NotificationBridge bridge : engines) {
            if (bridge.schedules != null) bridge.events.invokeMethod("changed", bridge.snapshot());
        }
    }

    @Override public void onAttachedToEngine(FlutterPluginBinding binding) {
        engine = binding.getFlutterEngine();
        Context context = binding.getApplicationContext();
        manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
        BinaryMessenger messenger = binding.getBinaryMessenger();
        engines.add(this);
        events = new MethodChannel(messenger, "flet_android_notifications/bridge");
        events.setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "cancelTagged":
                    String tag = call.argument("tag");
                    Integer id = call.argument("id");
                    if (tag == null || tag.trim().isEmpty() || id == null) {
                        result.error("invalid_notification", "Missing tag or id", null);
                        break;
                    }
                    manager.cancel(tag, id);
                    result.success(null);
                    break;
                case "observe":
                    if (Boolean.TRUE.equals(call.arguments)) {
                        schedules = context.getSharedPreferences("scheduled_notifications", Context.MODE_PRIVATE);
                        schedules.registerOnSharedPreferenceChangeListener(observer);
                    } else {
                        unwatch();
                    }
                    result.success(null);
                    break;
                case "worker":
                    Uri uri = Uri.parse("content://" + context.getPackageName() + ".flet.notification.bridge/call");
                    messenger.setMessageHandler(CHANNEL, (data, reply) -> {
                        byte[] bytes = new byte[data.remaining()];
                        data.get(bytes);
                        io.execute(() -> exchange(context, uri, bytes, reply));
                    });
                    result.success(null);
                    break;
                default: result.notImplemented();
            }
        });
    }

    private void unwatch() {
        if (schedules != null) schedules.unregisterOnSharedPreferenceChangeListener(observer);
        schedules = null;
    }

    @Override public void onDetachedFromEngine(FlutterPluginBinding binding) {
        unwatch();
        engines.remove(this);
        events.setMethodCallHandler(null);
        engine = null;
    }

    static ByteBuffer error(Exception e) {
        String code = e instanceof java.net.SocketTimeoutException ? "bridge_timeout"
            : e instanceof java.io.IOException ? "bridge_disconnected" : "notification_bridge";
        return codec.encodeErrorEnvelope(code, e.getClass().getSimpleName(), null);
    }

    private static void exchange(Context context, Uri uri, byte[] request, BinaryMessenger.BinaryReply reply) {
        try (ParcelFileDescriptor fd = context.getContentResolver().openFileDescriptor(uri, "rw")) {
            if (fd == null) throw new IOException("Missing notification provider");
            try (DataOutputStream out = new DataOutputStream(new ParcelFileDescriptor.AutoCloseOutputStream(fd.dup()));
                 DataInputStream in = new DataInputStream(new ParcelFileDescriptor.AutoCloseInputStream(fd.dup()))) {
                out.writeInt(request.length);
                out.write(request);
                out.flush();
                byte[] response = new byte[in.readInt()];
                in.readFully(response);
                reply.reply(ByteBuffer.allocateDirect(response.length).put(response));
            }
        } catch (Exception e) {
            reply.reply(error(e));
        }
    }

    static void dispatch(Context context, byte[] data, MethodChannel.Result result) {
        main.post(() -> {
            try {
                var call = codec.decodeMethodCall(ByteBuffer.wrap(data));
                switch (call.method) {
                    case "show": case "cancel": case "cancelAll": case "zonedSchedule":
                    case "cancelAllPendingNotifications":
                    case "getActiveNotifications": case "pendingNotificationRequests": break;
                    default: throw new IllegalArgumentException("Invalid worker operation");
                }
                var plugin = owner(context);
                plugin.onMethodCall(call, result);
                if ("show".equals(call.method)) changed();
            } catch (Exception e) {
                result.error("notification_bridge", e.toString(), null);
            }
        });
    }

    private static FlutterLocalNotificationsPlugin owner(Context context) {
        for (int i = engines.size() - 1; i >= 0; i--) {
            var plugin = engines.get(i).engine.getPlugins().get(FlutterLocalNotificationsPlugin.class);
            if (plugin != null) return (FlutterLocalNotificationsPlugin) plugin;
        }
        main.removeCallbacks(release);
        if (cold == null) {
            cold = new FlutterEngine(context, (String[]) null, false);
            cold.getPlugins().add(new FlutterLocalNotificationsPlugin());
        }
        main.postDelayed(release, 3000);
        return (FlutterLocalNotificationsPlugin) cold.getPlugins().get(FlutterLocalNotificationsPlugin.class);
    }
}
