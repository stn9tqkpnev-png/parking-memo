#!/data/data/com.termux/files/usr/bin/bash
# 駐車メモ: 車のBluetooth切断で自動記録 / 除外エリア対応
# Termuxで実行: bash build_parking.sh
set -e
D="$HOME/parking-app"
rm -rf "$D/src"
mkdir -p "$D/src/com/workbenchnote/parkingmemo"
cd "$D"

echo "== パッケージ導入 =="
pkg install -y openjdk-17 aapt2 d8 apksigner zip curl
pkg install -y zipalign 2>/dev/null || true

echo "== ソース生成 =="
cat > AndroidManifest.xml <<'MANIFESTEOF'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.workbenchnote.parkingmemo"
    android:versionCode="6"
    android:versionName="1.5">
    <uses-sdk android:minSdkVersion="26" android:targetSdkVersion="34"/>
    <uses-permission android:name="android.permission.BLUETOOTH_CONNECT"/>
    <uses-permission android:name="android.permission.ACCESS_FINE_LOCATION"/>
    <uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION"/>
    <uses-permission android:name="android.permission.INTERNET"/>
    <uses-permission android:name="android.permission.ACCESS_BACKGROUND_LOCATION"/>
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS"/>
    <application android:hasFragileUserData="true" android:label="駐車メモ" android:icon="@mipmap/icon"
        android:theme="@android:style/Theme.DeviceDefault"
        android:allowBackup="false">
        <activity android:name=".MainActivity" android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN"/>
                <category android:name="android.intent.category.LAUNCHER"/>
            </intent-filter>
        </activity>
        <activity android:name=".MapPickActivity" android:exported="false"
            android:windowSoftInputMode="adjustResize"/>
        <receiver android:name=".BtReceiver" android:exported="true">
            <intent-filter>
                <action android:name="android.bluetooth.device.action.ACL_DISCONNECTED"/>
            </intent-filter>
        </receiver>
    </application>
</manifest>
MANIFESTEOF

cat > src/com/workbenchnote/parkingmemo/Store.java <<'JAVAEOF'
package com.workbenchnote.parkingmemo;

import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.location.Location;
import android.location.LocationListener;
import android.location.LocationManager;
import android.net.Uri;
import android.os.Bundle;
import android.os.SystemClock;
import android.os.CancellationSignal;
import android.os.Handler;
import android.os.Looper;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.Consumer;

class Store {
    static class Zone {
        String name;
        double lat, lon;
        float r;
        String url = "";
    }

    static SharedPreferences p(Context c) {
        return c.getSharedPreferences("p", Context.MODE_PRIVATE);
    }

    static List<Zone> zones(Context c) {
        java.util.ArrayList<Zone> out = new java.util.ArrayList<Zone>();
        String s = p(c).getString("zones", "");
        if (s != null) {
            for (String line : s.split("\n")) {
                if (line.isEmpty()) continue;
                String[] f = line.split("\t");
                if (f.length >= 4) {
                    try {
                        Zone z = new Zone();
                        z.name = f[0];
                        z.lat = Double.parseDouble(f[1]);
                        z.lon = Double.parseDouble(f[2]);
                        z.r = Float.parseFloat(f[3]);
                        z.url = f.length >= 5 ? f[4] : "";
                        out.add(z);
                    } catch (Exception e) { }
                }
            }
        }
        return out;
    }

    static void saveZones(Context c, List<Zone> l) {
        StringBuilder sb = new StringBuilder();
        for (Zone z : l) {
            sb.append(z.name).append("\t");
            sb.append(z.lat).append("\t");
            sb.append(z.lon).append("\t");
            sb.append(z.r).append("\t");
            sb.append(z.url == null ? "" : z.url);
            sb.append("\n");
        }
        p(c).edit().putString("zones", sb.toString()).commit();
    }

    // 除外エリア内ならそのエリアを返す(外ならnull)
    static Zone inZone(Context c, Location loc) {
        Zone first = null;
        for (Zone z : zones(c)) {
            float[] d = new float[1];
            android.location.Location.distanceBetween(loc.getLatitude(), loc.getLongitude(), z.lat, z.lon, d);
            if (d[0] <= z.r + Math.min(acc(loc), 50f)) {
                if (z.url != null && !z.url.isEmpty()) return z;
                if (first == null) first = z;
            }
        }
        return first;
    }

    static Location lastKnown(Context c) {
        LocationManager lm = (LocationManager) c.getSystemService(Context.LOCATION_SERVICE);
        Location best = null;
        try {
            for (String pv : lm.getProviders(true)) {
                Location l = lm.getLastKnownLocation(pv);
                if (l != null && (best == null || l.getTime() > best.getTime())) best = l;
            }
        } catch (Exception e) { }
        return best;
    }

    static float acc(Location l) {
        return l.hasAccuracy() ? l.getAccuracy() : 9999f;
    }

    // 呼び出した時刻より後に計算された測位だけを使う。結果はメインスレッドで1回だけ返す(失敗時はnull)
    // 精度15m以内が出たら即確定。出なければ timeoutMs 待って、最も精度のよいものを返す
    static void fresh(final Context ctx, long timeoutMs, final Consumer<Location> result) {
        final long t0 = SystemClock.elapsedRealtimeNanos() - 1000000000L;
        final AtomicBoolean done = new AtomicBoolean(false);
        final Location[] best = new Location[1];
        final Handler h = new Handler(Looper.getMainLooper());
        final LocationManager lm = (LocationManager) ctx.getSystemService(Context.LOCATION_SERVICE);
        final LocationListener[] ls = new LocationListener[1];
        final Runnable finish = new Runnable() {
            public void run() {
                if (!done.compareAndSet(false, true)) return;
                try {
                    if (ls[0] != null) lm.removeUpdates(ls[0]);
                } catch (Exception e) { }
                result.accept(best[0]);
            }
        };
        final java.util.ArrayList<Location> fixes = new java.util.ArrayList<Location>();
        ls[0] = new LocationListener() {
            public void onLocationChanged(Location fx) {
                if (done.get()) return;
                if (fx.getElapsedRealtimeNanos() < t0) return;
                fixes.add(fx);
                if (best[0] == null || acc(fx) < acc(best[0])) best[0] = fx;
                // 精度15m以内が、近い場所で2回そろったら確定。飛んだ測位1回では確定しない
                if (acc(fx) <= 15f) {
                    int near = 0;
                    for (Location f : fixes) {
                        float[] d = new float[1];
                        Location.distanceBetween(fx.getLatitude(), fx.getLongitude(), f.getLatitude(), f.getLongitude(), d);
                        if (d[0] <= 25f && acc(f) <= 30f) near++;
                    }
                    if (near >= 2 && fx.getElapsedRealtimeNanos() - t0 > 5000000000L) { best[0] = fx; finish.run(); }
                }
            }
            public void onProviderEnabled(String p) { }
            public void onProviderDisabled(String p) { }
            public void onStatusChanged(String p, int st, Bundle b) { }
        };
        try {
            boolean any = false;
            if (lm.getProviders(true).contains("fused")) {
                lm.requestLocationUpdates("fused", 0L, 0f, ls[0], Looper.getMainLooper());
                any = true;
            } else {
                if (lm.isProviderEnabled(LocationManager.GPS_PROVIDER)) {
                    lm.requestLocationUpdates(LocationManager.GPS_PROVIDER, 0L, 0f, ls[0], Looper.getMainLooper());
                    any = true;
                }
                if (lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER)) {
                    lm.requestLocationUpdates(LocationManager.NETWORK_PROVIDER, 0L, 0f, ls[0], Looper.getMainLooper());
                    any = true;
                }
            }
            if (!any) {
                finish.run();
                return;
            }
            h.postDelayed(finish, timeoutMs);
        } catch (Exception e) {
            finish.run();
        }
    }

    static void addRecord(Context c, Location l) {
        long t = System.currentTimeMillis();
        String accS = l.hasAccuracy() ? String.valueOf(Math.round(l.getAccuracy())) : "";
        String line = t + "\t" + l.getLatitude() + "\t" + l.getLongitude() + "\t\t" + accS;
        String old = p(c).getString("hist", "");
        String[] a = old.isEmpty() ? new String[0] : old.split("\n");
        StringBuilder sb = new StringBuilder(line);
        for (int i = 0; i < a.length && i < 49; i++) sb.append("\n").append(a[i]);
        p(c).edit().putString("hist", sb.toString())
            .putString("lat", String.valueOf(l.getLatitude()))
            .putString("lon", String.valueOf(l.getLongitude()))
            .commit();
    }

    static void addRecordManual(Context c, Location l) {
        long t = System.currentTimeMillis();
        String accS = l.hasAccuracy() ? String.valueOf(Math.round(l.getAccuracy())) : "";
        String line = t + "\t" + l.getLatitude() + "\t" + l.getLongitude() + "\t\t" + accS + "\tM";
        String old = p(c).getString("hist", "");
        String[] a = old.isEmpty() ? new String[0] : old.split("\n");
        StringBuilder sb = new StringBuilder(line);
        for (int i = 0; i < a.length && i < 49; i++) sb.append("\n").append(a[i]);
        p(c).edit().putString("hist", sb.toString())
            .putString("lat", String.valueOf(l.getLatitude()))
            .putString("lon", String.valueOf(l.getLongitude()))
            .commit();
    }

    static Intent mapIntent(String lat, String lon) {
        Intent i = new Intent(Intent.ACTION_VIEW,
            Uri.parse("geo:0,0?q=" + lat + "," + lon + "(Parked)"));
        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        return i;
    }
}
JAVAEOF

cat > src/com/workbenchnote/parkingmemo/BtReceiver.java <<'JAVAEOF'
package com.workbenchnote.parkingmemo;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.bluetooth.BluetoothDevice;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.location.Location;
import android.location.LocationManager;
import android.os.CancellationSignal;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.Consumer;

public class BtReceiver extends BroadcastReceiver {

    static float acc(Location l) {
        return l.hasAccuracy() ? l.getAccuracy() : 9999f;
    }

    @Override
    public void onReceive(Context c, Intent i) {
        if (!"android.bluetooth.device.action.ACL_DISCONNECTED".equals(i.getAction())) return;
        android.bluetooth.BluetoothDevice dev = (android.bluetooth.BluetoothDevice) i.getParcelableExtra("android.bluetooth.device.extra.DEVICE");
        String car = Store.p(c).getString("car", "");
        if (dev == null || car == null || car.isEmpty() || !car.equals(dev.getAddress())) return;
        final android.content.BroadcastReceiver.PendingResult pr = goAsync();
        final android.content.Context app = c.getApplicationContext();
        Store.fresh(app, 10000, loc -> {
            new Thread(() -> {
                android.location.Location l = loc;
                if (l == null) {
                    try { l = Store.lastKnown(app); } catch (Throwable t) { }
                }
                try { handle(app, l); } finally { pr.finish(); }
            }).start();
        });
    }

    static void handle(Context ctx, Location loc) {
        if (loc == null) {
            note(ctx, "位置を取得できませんでした", null);
            return;
        }
        Store.Zone z = Store.inZone(ctx, loc);
        if (z != null) {
            if (z.url == null || z.url.trim().isEmpty()) return;
            String url = z.url.trim();
            try {
                java.net.HttpURLConnection con = (java.net.HttpURLConnection) new java.net.URL(url).openConnection();
                con.setConnectTimeout(10000);
                con.setReadTimeout(20000);
                con.setRequestMethod("GET");
                int code = con.getResponseCode();
                try {
                    java.io.InputStream is = code >= 400 ? con.getErrorStream() : con.getInputStream();
                    if (is != null) {
                        byte[] buf = new byte[1024];
                        while (is.read(buf) > 0) { }
                        is.close();
                    }
                } catch (Exception e2) { }
                if (code >= 200 && code < 400) {
                    note(ctx, "SESAMEの解錠リクエストを送信しました（" + z.name + "）", null);
                } else {
                    note(ctx, "解錠リクエストに失敗しました（HTTP " + code + "）", null);
                }
            } catch (Exception e) {
                if (e instanceof java.net.SocketTimeoutException) {
                    note(ctx, "解錠リクエストの結果を確認できませんでした（時間切れ）", null);
                } else {
                    note(ctx, "解錠リクエストに失敗しました（通信エラー）", null);
                }
            }
            return;
        }
        Store.addRecord(ctx, loc);
        String time = new java.text.SimpleDateFormat("HH:mm", java.util.Locale.JAPAN).format(new java.util.Date());
        String acc = "";
        if (loc.hasAccuracy()) acc = "(精度±" + Math.round(loc.getAccuracy()) + "m)";
        if ((android.os.SystemClock.elapsedRealtimeNanos() - loc.getElapsedRealtimeNanos()) / 1000000000L > 15) acc = acc + "(古い位置の可能性)";
        note(ctx, time + " に駐車位置を保存" + acc + "。タップで地図を開く", Store.mapIntent(String.valueOf(loc.getLatitude()), String.valueOf(loc.getLongitude())));
    }

    static void note(Context ctx, String text, Intent open) {
        try {
            NotificationManager nm =
                (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
            nm.createNotificationChannel(
                new NotificationChannel("p", "駐車", NotificationManager.IMPORTANCE_LOW));
            Notification.Builder b = new Notification.Builder(ctx, "p")
                .setSmallIcon(android.R.drawable.ic_dialog_map)
                .setContentTitle("駐車メモ")
                .setContentText(text)
                .setAutoCancel(true);
            if (open != null) {
                b.setContentIntent(PendingIntent.getActivity(ctx, 0, open,
                    PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT));
            }
            nm.notify(1, b.build());
        } catch (Exception e) { }
    }
}
JAVAEOF

cat > src/com/workbenchnote/parkingmemo/MainActivity.java <<'JAVAEOF'
package com.workbenchnote.parkingmemo;

import android.app.Activity;
import android.app.AlertDialog;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.location.Address;
import android.location.Geocoder;
import android.location.Location;
import android.os.Bundle;
import android.provider.Settings;
import android.text.InputType;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;

public class MainActivity extends Activity {
    static final String BT = "android.permission.BLUETOOTH_CONNECT";
    static final String FINE = "android.permission.ACCESS_FINE_LOCATION";
    static final String BG = "android.permission.ACCESS_BACKGROUND_LOCATION";
    static final String NOTI = "android.permission.POST_NOTIFICATIONS";

    TextView status;
    LinearLayout hist;
    LinearLayout zoneBox;

    boolean has(String p) { return checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED; }
    int dp(int v) { return (int) (v * getResources().getDisplayMetrics().density); }

    static final int C_BG = 0xFF17191C;
    static final int C_CARD = 0xFF101215;
    static final int C_PANEL = 0xFF26292F;
    static final int C_BORDER = 0xFF2E3238;
    static final int C_TEXT = 0xFFF2F4F7;
    static final int C_SUB = 0xFFA7B0BC;
    static final int C_ACCENT = 0xFF2563EB;
    static final int C_CHIP = 0xFF26292F;
    static final int C_LINE = 0xFF2C3036;

    android.graphics.drawable.GradientDrawable roundBg(int color, int rDp, int stroke) {
        android.graphics.drawable.GradientDrawable g = new android.graphics.drawable.GradientDrawable();
        g.setColor(color);
        g.setCornerRadius(dp(rDp));
        if (stroke != 0) g.setStroke(dp(1), stroke);
        return g;
    }

    void styleBtn(Button b, boolean primary) {
        b.setBackground(roundBg(primary ? C_ACCENT : C_CARD, 12, primary ? 0 : C_BORDER));
        b.setTextColor(primary ? 0xFFFFFFFF : C_TEXT);
        b.setTextSize(14);
        b.setAllCaps(false);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.setMargins(0, 0, 0, dp(8));
        b.setLayoutParams(lp);
        b.setPadding(dp(12), dp(12), dp(12), dp(12));
    }

    void styleChip(Button b) {
        b.setBackground(roundBg(C_CHIP, 20, 0));
        b.setTextColor(C_SUB);
        b.setTextSize(13);
        b.setAllCaps(false);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.setMargins(0, 0, 0, dp(8));
        b.setLayoutParams(lp);
        b.setPadding(dp(12), dp(8), dp(12), dp(8));
    }
    void toast(String s) { Toast.makeText(this, s, Toast.LENGTH_LONG).show(); }

    Button btn(LinearLayout root, String t, View.OnClickListener l) {
        Button b = new Button(this);
        b.setText(t);
        b.setOnClickListener(l);
        root.addView(b);
        styleBtn(b, false);
        return b;
    }

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        ScrollView sv = new ScrollView(this);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(16), dp(48), dp(16), dp(24));
        sv.addView(root);
        setContentView(sv);
        sv.setBackgroundColor(C_BG);
        getWindow().setStatusBarColor(C_BG);
        getWindow().getDecorView().setSystemUiVisibility(0);

        status = new TextView(this);
        status.setTextSize(15);
        root.addView(status);
        status.setTextColor(C_SUB);
        status.setBackground(roundBg(C_PANEL, 14, C_BORDER));
        status.setPadding(dp(12), dp(10), dp(12), dp(10));
        LinearLayout.LayoutParams slp = new LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        slp.setMargins(0, 0, 0, dp(12));
        status.setLayoutParams(slp);

        btn(root, "1. 権限を許可する", v -> askPerms());
        btn(root, "2. 車のBluetoothを選ぶ", v -> pickCar());
        btn(root, "3. 電池の最適化設定を開く", v ->
            startActivity(new Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)));
        btn(root, "除外エリアを地図で登録", v ->
            startActivity(new Intent(this, MapPickActivity.class)));

        zoneBox = new LinearLayout(this);
        zoneBox.setOrientation(LinearLayout.VERTICAL);
        root.addView(zoneBox);

        styleBtn(btn(root, "いまの場所を手動で保存", v -> manualSave()), true);

        hist = new LinearLayout(this);
        hist.setOrientation(LinearLayout.VERTICAL);
        hist.setPadding(0, dp(16), 0, 0);
        root.addView(hist);
    }

    @Override
    protected void onResume() {
        super.onResume();
        refresh();
    }

    void refresh() {
        String car = Store.p(this).getString("carName", "未設定");
        status.setText("車のBluetooth: " + car
            + "\nBluetooth権限: " + (has(BT) ? "OK" : "未許可")
            + "\n位置情報: " + (has(FINE) ? "OK" : "未許可")
            + "\n位置情報「常に許可」: " + (has(BG) ? "OK" : "未許可")
            + "\n通知: " + (has(NOTI) ? "OK" : "未許可"));

        zoneBox.removeAllViews();
        TextView h = new TextView(this);
        h.setText("\n除外エリア(タップで編集)");
        h.setTextColor(C_SUB);
        h.setTextSize(13);
        zoneBox.addView(h);
        List<Store.Zone> zs = Store.zones(this);
        for (int i = 0; i < zs.size(); i++) {
            final int idx = i;
            Store.Zone z = zs.get(i);
            Button zb = new Button(this);
            zb.setText(z.name + " (半径" + (int) z.r + "m)");
            styleChip(zb);
            zb.setOnClickListener(v -> editZone(idx));
            zoneBox.addView(zb);
        }

        hist.removeAllViews();
        TextView hh = new TextView(this);
        hh.setText("履歴(タップで地図 / 長押しで削除)");
        hh.setTextColor(C_SUB);
        hh.setTextSize(13);
        hist.addView(hh);
        String hs = Store.p(this).getString("hist", "");
        if (hs.isEmpty()) {
            TextView none = new TextView(this);
            none.setText("まだありません");
            none.setTextColor(C_SUB);
            hist.addView(none);
        } else {
            SimpleDateFormat f = new SimpleDateFormat("yyyy/M/d(E) HH:mm", Locale.JAPAN);
            String[] lines = hs.split("\n");
            for (int i = 0; i < lines.length && i < 50; i++) {
                String[] a = lines[i].split("\t");
                if (a.length < 3) continue;
                try {
                    final String lat = a[1];
                    final String lon = a[2];
                    final String ts = a[0];
                    StringBuilder sb = new StringBuilder();
                    sb.append(f.format(new Date(Long.parseLong(a[0])))).append("\n");
                    if (a.length >= 4 && !a[3].isEmpty()) {
                        sb.append(a[3]);
                    } else {
                        sb.append(lat, 0, Math.min(8, lat.length())).append(", ")
                          .append(lon, 0, Math.min(9, lon.length())).append("(住所を取得中)");
                        resolve(a[0], lat, lon);
                    }
                    if (a.length >= 5 && !a[4].isEmpty()) sb.append("  (精度±").append(a[4]).append("m)");
                    if (a.length >= 6 && "M".equals(a[5])) sb.append(" （手動）");
                    TextView tv = new TextView(this);
                    tv.setText(sb.toString());
                    tv.setTextColor(C_TEXT);
                    android.text.SpannableString spn = new android.text.SpannableString(sb.toString());
                    int mi = sb.indexOf("（手動）");
                    if (mi >= 0) spn.setSpan(new android.text.style.ForegroundColorSpan(C_ACCENT), mi, mi + 4, 0);
                    tv.setText(spn);
                    tv.setTextSize(16);
                    tv.setPadding(0, dp(12), 0, dp(12));
                    tv.setOnClickListener(v -> openMap(lat, lon));
                    tv.setOnLongClickListener(v -> {
                        confirmDelHist(ts);
                        return true;
                    });
                    hist.addView(tv);
                    View dv = new View(this);
                    dv.setBackgroundColor(C_LINE);
                    dv.setLayoutParams(new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 1));
                    hist.addView(dv);
                } catch (Exception e) { }
            }
        }
    }


    final java.util.Set<String> busy = new java.util.HashSet<String>();

    // 座標→住所。バックグラウンドで1回だけ取得して履歴に保存する
    void resolve(final String ts, final String lat, final String lon) {
        synchronized (busy) {
            if (busy.size() >= 3 || !busy.add(ts)) return;
        }
        new Thread(() -> {
            String addr = "";
            try {
                if (Geocoder.isPresent()) {
                    List<Address> r = new Geocoder(this, Locale.JAPAN)
                        .getFromLocation(Double.parseDouble(lat), Double.parseDouble(lon), 1);
                    if (r != null && !r.isEmpty()) {
                        String t = r.get(0).getAddressLine(0);
                        if (t != null) {
                            addr = t.replaceFirst("^日本、?\\s*", "")
                                    .replaceFirst("〒\\d{3}-\\d{4}\\s*", "")
                                    .replace('\t', ' ').replace('\n', ' ').trim();
                        }
                    }
                }
            } catch (Exception e) { }
            final String res = addr;
            if (!res.isEmpty()) {
                synchronized (Store.class) {
                    String hs = Store.p(this).getString("hist", "");
                    StringBuilder nb = new StringBuilder();
                    for (String line : hs.split("\n")) {
                        if (line.isEmpty()) continue;
                        String[] a = line.split("\t");
                        if (a.length >= 3 && a[0].equals(ts)) {
                            line = a[0] + "\t" + a[1] + "\t" + a[2] + "\t" + res
                                 + (a.length >= 5 ? "\t" + a[4] : "") + (a.length >= 6 ? "\t" + a[5] : "");
                        }
                        if (nb.length() > 0) nb.append("\n");
                        nb.append(line);
                    }
                    Store.p(this).edit().putString("hist", nb.toString()).commit();
                }
            }
            synchronized (busy) {
                busy.remove(ts);
            }
            runOnUiThread(() -> {
                if (!res.isEmpty()) refresh();
            });
        }).start();
    }

    void confirmDelHist(final String ts) {
        new AlertDialog.Builder(this)
            .setTitle("この履歴を削除しますか?")
            .setPositiveButton("削除", (d, w) -> {
                synchronized (Store.class) {
                    String hs = Store.p(this).getString("hist", "");
                    StringBuilder nb = new StringBuilder();
                    for (String line : hs.split("\n")) {
                        if (line.isEmpty()) continue;
                        if (line.startsWith(ts + "\t")) continue;
                        if (nb.length() > 0) nb.append("\n");
                        nb.append(line);
                    }
                    Store.p(this).edit().putString("hist", nb.toString()).commit();
                }
                refresh();
            })
            .setNegativeButton("キャンセル", null)
            .show();
    }

    void openMap(String lat, String lon) {
        try {
            startActivity(Store.mapIntent(lat, lon));
        } catch (Exception e) {
            toast("地図アプリを開けませんでした");
        }
    }

    void askPerms() {
        List<String> need = new ArrayList<String>();
        for (String p : new String[] { BT, FINE, NOTI }) {
            if (!has(p)) need.add(p);
        }
        if (!need.isEmpty()) {
            requestPermissions(need.toArray(new String[0]), 1);
        } else if (!has(BG)) {
            requestPermissions(new String[] { BG }, 2);
        } else {
            toast("すべて許可済みです");
        }
    }

    @Override
    public void onRequestPermissionsResult(int code, String[] p, int[] r) {
        super.onRequestPermissionsResult(code, p, r);
        if (code == 1 && has(FINE) && !has(BG)) {
            requestPermissions(new String[] { BG }, 2);
        }
        refresh();
    }

    void pickCar() {
        BluetoothAdapter ad = BluetoothAdapter.getDefaultAdapter();
        if (ad == null || !has(BT)) {
            toast("先に権限を許可してください");
            return;
        }
        final List<BluetoothDevice> l = new ArrayList<BluetoothDevice>(ad.getBondedDevices());
        if (l.isEmpty()) {
            toast("ペアリング済みのデバイスがありません");
            return;
        }
        final String[] names = new String[l.size()];
        for (int i = 0; i < names.length; i++) names[i] = l.get(i).getName();
        new AlertDialog.Builder(this)
            .setTitle("車のBluetoothを選択")
            .setItems(names, (d, w) -> {
                Store.p(this).edit()
                    .putString("car", l.get(w).getAddress())
                    .putString("carName", names[w]).commit();
                refresh();
            }).show();
    }

    void addZone() {
        final Location loc = Store.lastKnown(this);
        if (loc == null) {
            toast("現在地を取得できません。位置情報の権限を確認してください");
            return;
        }
        final EditText name = new EditText(this);
        name.setHint("名前(例: 自宅)");
        final EditText rad = new EditText(this);
        rad.setInputType(InputType.TYPE_CLASS_NUMBER);
        rad.setHint("半径(m)");
        rad.setText("150");
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(20), dp(8), dp(20), 0);
        box.addView(name);
        box.addView(rad);
        long ageMin = (System.currentTimeMillis() - loc.getTime()) / 60000;
        new AlertDialog.Builder(this)
            .setTitle("除外エリアを追加(位置は" + ageMin + "分前の取得)")
            .setView(box)
            .setPositiveButton("追加", (d, w) -> {
                Store.Zone z = new Store.Zone();
                z.name = name.getText().toString().replace('\t', ' ').replace('\n', ' ').trim();
                if (z.name.isEmpty()) z.name = "除外エリア";
                z.lat = loc.getLatitude();
                z.lon = loc.getLongitude();
                try {
                    z.r = Float.parseFloat(rad.getText().toString());
                } catch (Exception e) {
                    z.r = 150;
                }
                List<Store.Zone> zs = Store.zones(this);
                zs.add(z);
                Store.saveZones(this, zs);
                refresh();
            })
            .setNegativeButton("キャンセル", null)
            .show();
    }

    void editZone(final int idx) {
        List<Store.Zone> zs0 = Store.zones(this);
        if (idx < 0 || idx >= zs0.size()) return;
        Store.Zone z0 = zs0.get(idx);
        final EditText name = new EditText(this);
        name.setHint("名前(例: 自宅)");
        name.setText(z0.name);
        final EditText rad = new EditText(this);
        rad.setInputType(InputType.TYPE_CLASS_NUMBER);
        rad.setHint("半径(m)");
        rad.setText(String.valueOf((int) z0.r));
        final EditText url = new EditText(this);
        url.setHint("解錠URL（任意）");
        url.setText(z0.url == null ? "" : z0.url);
        TextView note = new TextView(this);
        note.setText("場所（中心）は「地図で選び直す」で変更できます");
        note.setTextColor(C_SUB);
        note.setTextSize(13);
        Button del = new Button(this);
        del.setText("この除外エリアを削除");
        del.setTextColor(0xFFFF8A8A);
        del.setAllCaps(false);
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        box.setPadding(dp(20), dp(8), dp(20), 0);
        box.addView(name);
        box.addView(rad);
        box.addView(url);
        box.addView(note);
        box.addView(del);
        final AlertDialog[] holder = new AlertDialog[1];
        del.setOnClickListener(v -> {
            if (holder[0] != null) holder[0].dismiss();
            confirmDel(idx);
        });
        holder[0] = new AlertDialog.Builder(this)
            .setTitle("除外エリアを編集")
            .setView(box)
            .setPositiveButton("保存", (d, w) -> saveZoneEdit(idx, name, rad, url))
            .setNeutralButton("地図で選び直す", (d, w) -> {
                Intent it = new Intent(this, MapPickActivity.class);
                it.putExtra("editIdx", idx);
                it.putExtra("editName", name.getText().toString());
                it.putExtra("editRad", rad.getText().toString());
                it.putExtra("editUrl", url.getText().toString());
                startActivity(it);
            })
            .setNegativeButton("キャンセル", null)
            .show();
    }

    void saveZoneEdit(final int idx, EditText name, EditText rad, EditText url) {
        float r;
        try {
            r = Float.parseFloat(rad.getText().toString().trim());
        } catch (Exception e) {
            r = 0;
        }
        if (r <= 0) {
            toast("半径は1以上の数字で入力してください");
            return;
        }
        synchronized (Store.class) {
            List<Store.Zone> zs = Store.zones(this);
            if (idx < 0 || idx >= zs.size()) return;
            Store.Zone z = zs.get(idx);
            z.name = name.getText().toString().replace('\t', ' ').replace('\n', ' ').trim();
            if (z.name.isEmpty()) z.name = "除外エリア";
            z.r = r;
            z.url = url.getText().toString().replace('\t', ' ').replace('\n', ' ').trim();
            Store.saveZones(this, zs);
        }
        toast("変更を保存しました");
        refresh();
    }

    void confirmDel(final int idx) {
        List<Store.Zone> zs0 = Store.zones(this);
        if (idx < 0 || idx >= zs0.size()) return;
        String nm = zs0.get(idx).name;
        new AlertDialog.Builder(this)
            .setTitle("「" + nm + "」を削除しますか?")
            .setPositiveButton("削除", (d, w) -> {
                synchronized (Store.class) {
                    List<Store.Zone> zs = Store.zones(this);
                    if (idx < zs.size()) zs.remove(idx);
                    Store.saveZones(this, zs);
                }
                refresh();
            })
            .setNegativeButton("キャンセル", null)
            .show();
    }

    void openLast() {
        String lat = Store.p(this).getString("lat", "");
        String lon = Store.p(this).getString("lon", "");
        if (lat.isEmpty()) {
            toast("保存された駐車位置がありません");
            return;
        }
        try {
            startActivity(Store.mapIntent(lat, lon));
        } catch (Exception e) {
            toast("地図アプリを開けませんでした");
        }
    }

    void manualSave() {
        if (!has(FINE)) {
            toast("先に位置情報を許可してください");
            return;
        }
        toast("現在地を取得中...(最大10秒)");
        Store.fresh(this, 10000, fx -> {
            if (fx == null) {
                toast("現在地を取得できませんでした");
                return;
            }
            Store.addRecordManual(this, fx);
            toast("保存しました(精度±" + Math.round(fx.getAccuracy()) + "m)");
            refresh();
        });
    }
}
JAVAEOF

cat > src/com/workbenchnote/parkingmemo/MapPickActivity.java <<'JAVAEOF'
package com.workbenchnote.parkingmemo;

import android.app.Activity;
import android.app.AlertDialog;
import android.location.Location;
import android.location.LocationManager;
import android.os.Bundle;
import android.os.CancellationSignal;
import android.os.Handler;
import android.os.Looper;
import android.webkit.JavascriptInterface;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Toast;
import java.util.List;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.Consumer;

public class MapPickActivity extends Activity {
    WebView wv;
    int editIdx = -1;

    String readAsset(String n) throws java.io.IOException {
        java.io.InputStream in = getAssets().open(n);
        java.io.ByteArrayOutputStream bo = new java.io.ByteArrayOutputStream();
        byte[] buf = new byte[4096];
        int r;
        while ((r = in.read(buf)) > 0) bo.write(buf, 0, r);
        in.close();
        return bo.toString("UTF-8");
    }

    static String esc(String s) {
        return s.replace("\\", "\\\\").replace("\"", "\\\"").replace("<", "\\x3c")
                .replace("\n", " ").replace("\r", " ");
    }

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        wv = new WebView(this);
        wv.setBackgroundColor(0xFF17191C);
        getWindow().setStatusBarColor(0xFF17191C);
        setContentView(wv);
        WebSettings st = wv.getSettings();
        st.setJavaScriptEnabled(true);
        st.setDomStorageEnabled(true);
        wv.addJavascriptInterface(new Bridge(), "Android");
        wv.setWebViewClient(new WebViewClient() {
            boolean started = false;

            @Override
            public void onPageFinished(WebView v, String u) {
                if (started) return;
                started = true;
                v.evaluateJavascript("msg('現在地を取得中...')", null);
                doLocate(true);
            }
        });

        editIdx = getIntent().getIntExtra("editIdx", -1);
        List<Store.Zone> allZones = Store.zones(this);
        Store.Zone editZone = (editIdx >= 0 && editIdx < allZones.size())
            ? allZones.get(editIdx) : null;
        if (editZone == null) editIdx = -1;
        double lat = 35.68, lon = 139.76;
        int zoom = 5;
        boolean has = false;
        if (editZone != null) {
            lat = editZone.lat;
            lon = editZone.lon;
            zoom = 18;
            has = true;
        } else {
            Location loc = Store.lastKnown(this);
            if (loc != null) {
                lat = loc.getLatitude();
                lon = loc.getLongitude();
                zoom = 15;
            }
        }
        String editName = editZone == null ? "" : editZone.name;
        String editUrl = (editZone == null || editZone.url == null) ? "" : editZone.url;
        int editRad = editZone == null ? 150 : Math.max(1, (int) editZone.r);
        if (editZone != null) {
            String en = getIntent().getStringExtra("editName");
            if (en != null) editName = en;
            String eu = getIntent().getStringExtra("editUrl");
            if (eu != null) editUrl = eu;
            String er = getIntent().getStringExtra("editRad");
            if (er != null) {
                try {
                    int v = Integer.parseInt(er.trim());
                    if (v > 0) editRad = v;
                } catch (Exception e) { }
            }
        }
        StringBuilder zj = new StringBuilder("[");
        for (int zi = 0; zi < allZones.size(); zi++) {
            if (zi == editIdx) continue;
            Store.Zone z = allZones.get(zi);
            if (zj.length() > 1) zj.append(",");
            zj.append("[\"").append(esc(z.name)).append("\",")
              .append(z.lat).append(",").append(z.lon).append(",").append(z.r).append("]");
        }
        zj.append("]");

        StringBuilder hj = new StringBuilder("[");
        String hs = Store.p(this).getString("hist", "");
        for (String line : hs.split("\n")) {
            String[] a = line.split("\t");
            if (a.length < 3) continue;
            try {
                double la = Double.parseDouble(a[1]);
                double lo = Double.parseDouble(a[2]);
                if (hj.length() > 1) hj.append(",");
                hj.append("[").append(la).append(",").append(lo).append("]");
            } catch (Exception e) { }
        }
        hj.append("]");

        try {
            String html = readAsset("map.html")
                .replace("__LAT__", String.valueOf(lat))
                .replace("__LON__", String.valueOf(lon))
                .replace("__ZOOM__", String.valueOf(zoom))
                .replace("__HAS__", String.valueOf(has))
                .replace("__ZONES__", zj.toString())
                .replace("__HIST__", hj.toString())
                .replace("__EDIT__", String.valueOf(editZone != null))
                .replace("__ENAME__", esc(editName))
                .replace("__EURL__", esc(editUrl))
                .replace("__ERAD__", String.valueOf(editRad));
            wv.loadDataWithBaseURL("https://parking.example/", html, "text/html", "utf-8", null);
        } catch (Exception e) {
            Toast.makeText(this, "地図画面を読み込めませんでした", Toast.LENGTH_LONG).show();
            finish();
        }
    }

    // 現在地を新しく測位してJavaScriptに返す(最大10秒)
    void doLocate(final boolean auto) {
        Store.fresh(this, 10000, fx -> {
            String js = fx == null ? "onLoc(null,null," + auto + ")"
                : "onLoc(" + fx.getLatitude() + "," + fx.getLongitude() + "," + auto + ")";
            wv.evaluateJavascript(js, null);
        });
    }

    public class Bridge {
        @JavascriptInterface
        public void locate() {
            runOnUiThread(new Runnable() {
                public void run() {
                    doLocate(false);
                }
            });
        }

        @JavascriptInterface
        public void save(String name, double lat, double lon, double r, String url) {
            String n = name == null ? "" : name;
            String cleanName = n.replace('\t', ' ').replace('\n', ' ').trim();
            if (cleanName.isEmpty()) cleanName = "除外エリア";
            String cleanUrl = url == null ? "" : url.replace("\t", " ").replace("\n", " ").trim();
            boolean edited = false;
            synchronized (Store.class) {
                List<Store.Zone> zs = Store.zones(MapPickActivity.this);
                Store.Zone z;
                if (editIdx >= 0 && editIdx < zs.size()) {
                    z = zs.get(editIdx);
                    edited = true;
                } else {
                    z = new Store.Zone();
                    zs.add(z);
                }
                z.name = cleanName;
                z.lat = lat;
                z.lon = lon;
                z.r = (float) r;
                z.url = cleanUrl;
                Store.saveZones(MapPickActivity.this, zs);
            }
            final boolean wasEdited = edited;
            runOnUiThread(new Runnable() {
                public void run() {
                    Toast.makeText(MapPickActivity.this,
                        wasEdited ? "変更を保存しました" : "登録しました",
                        Toast.LENGTH_SHORT).show();
                    finish();
                }
            });
        }

        @JavascriptInterface
        public void deleteZone() {
            runOnUiThread(new Runnable() {
                public void run() {
                    List<Store.Zone> zs0 = Store.zones(MapPickActivity.this);
                    if (editIdx < 0 || editIdx >= zs0.size()) return;
                    String nm = zs0.get(editIdx).name;
                    new AlertDialog.Builder(MapPickActivity.this)
                        .setTitle("「" + nm + "」を削除しますか?")
                        .setPositiveButton("削除", (d, w) -> {
                            synchronized (Store.class) {
                                List<Store.Zone> zs = Store.zones(MapPickActivity.this);
                                if (editIdx < zs.size()) zs.remove(editIdx);
                                Store.saveZones(MapPickActivity.this, zs);
                            }
                            Toast.makeText(MapPickActivity.this, "削除しました",
                                Toast.LENGTH_SHORT).show();
                            finish();
                        })
                        .setNegativeButton("キャンセル", null)
                        .show();
                }
            });
        }
    }
}
JAVAEOF

mkdir -p assets
cat > assets/map.html <<'HTMLEOF'
<!DOCTYPE html>
<html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<link rel="stylesheet" href="https://unpkg.com/leaflet@1.9.4/dist/leaflet.css">
<style>
html,body{margin:0;height:100%;font-family:sans-serif;background:#17191C;color:#F2F4F7}
#top{position:absolute;top:0;left:0;right:0;height:56px;padding:8px;box-sizing:border-box;display:flex;gap:6px;background:#17191C}
#q{flex:1;min-width:0}
#map{position:absolute;top:56px;bottom:190px;left:0;right:0}
#bar{position:absolute;bottom:0;left:0;right:0;height:190px;padding:8px;box-sizing:border-box;background:#17191C}
body.edit #bar{height:240px}
body.edit #map{bottom:240px}
.row{display:flex;gap:6px;margin-bottom:6px;align-items:center}
input{font-size:16px;padding:8px;min-width:0;background:#101215;color:#F2F4F7;border:1px solid #2E3238;border-radius:10px;box-sizing:border-box}
button{font-size:15px;padding:8px 12px;background:#101215;color:#F2F4F7;border:1px solid #2E3238;border-radius:10px}
#save{background:#2563EB;border-color:#2563EB;color:#fff;font-weight:700;padding:11px 12px}
#name{flex:1}
#rs{flex:1;accent-color:#2563EB;padding:0;border:none;background:transparent}
#rad{width:76px}
#msg{font-size:13px;color:#FFC46B;min-height:18px}
span{color:#A7B0BC}
</style></head><body>
<div id="top"><input id="q" placeholder="住所・地名で検索"><button id="go">検索</button><button id="loc">現在地</button></div>
<div id="map"></div>
<div id="bar">
<div class="row"><input id="name" placeholder="名前(例: 自宅)"></div>
<div class="row"><input id="url" placeholder="解錠URL（任意）" style="flex:1"></div>
<div class="row"><input id="rs" type="range" min="20" max="1000" step="10" value="150"><input id="rad" type="number" value="150"><span>m</span></div>
<div class="row"><button id="save" style="flex:1">この場所を除外エリアに登録</button></div>
<div class="row" id="delrow" style="display:none"><button id="del" style="flex:1;color:#ff8a8a">この除外エリアを削除</button></div>
<div id="msg">地図をタップして場所を選択。青い点は過去の駐車位置です</div>
</div>
<script src="https://unpkg.com/leaflet@1.9.4/dist/leaflet.js"></script>
<script>
var START=[__LAT__,__LON__],ZOOM=__ZOOM__,HAS=__HAS__,ZONES=__ZONES__,HIST=__HIST__,EDIT=__EDIT__,ENAME="__ENAME__",EURL="__EURL__",ERAD=__ERAD__;
function $(id){return document.getElementById(id);}
function msg(t){$('msg').textContent=t;}
function rad(){var r=parseFloat($('rad').value);return(isNaN(r)||r<=0)?150:r;}
var map=null,marker=null,circle=null;
if(EDIT){document.body.className='edit';$('name').value=ENAME;$('url').value=EURL;$('rad').value=ERAD;$('rs').value=Math.min(1000,Math.max(20,ERAD));$('save').textContent='変更を保存';$('delrow').style.display='flex';msg('場所・名前・半径・解錠URLを変更できます');}
function setPoint(ll){
  if(!map)return;
  if(!marker){
    circle=L.circle(ll,{radius:rad(),color:'#e33'}).addTo(map);
    marker=L.marker(ll,{draggable:true}).addTo(map);
    marker.on('drag',function(e){circle.setLatLng(e.target.getLatLng());});
  }else{marker.setLatLng(ll);circle.setLatLng(ll);}
}
function onLoc(lat,lon,auto){
  if(auto&&marker)return;
  if(lat===null||!map){msg(auto?'現在地を取得できませんでした。地図をタップして選択してください':'現在地を取得できませんでした');return;}
  var ll=L.latLng(lat,lon);
  map.setView(ll,18);setPoint(ll);msg('現在地を選択中。青い点は過去の駐車位置です');
}
if(typeof L==='undefined'){
  $('map').innerHTML='<p style="padding:16px">地図を読み込めません。ネット接続を確認して、開き直してください。</p>';
}else{
  map=L.map('map',{maxZoom:20}).setView(START,ZOOM);
  var gsiStd=L.tileLayer('https://cyberjapandata.gsi.go.jp/xyz/std/{z}/{x}/{y}.png',{maxZoom:20,maxNativeZoom:18,attribution:'<a href="https://maps.gsi.go.jp/development/ichiran.html">地理院タイル</a>'});
  var gsiPhoto=L.tileLayer('https://cyberjapandata.gsi.go.jp/xyz/seamlessphoto/{z}/{x}/{y}.jpg',{maxZoom:20,maxNativeZoom:18,attribution:'<a href="https://maps.gsi.go.jp/development/ichiran.html">地理院タイル</a>'});
  var osm=L.tileLayer('https://tile.openstreetmap.org/{z}/{x}/{y}.png',{maxZoom:20,maxNativeZoom:19,attribution:'&copy; OpenStreetMap'});
  var ok=0,ng=0;
  gsiStd.on('tileload',function(){ok++;});
  gsiStd.on('tileerror',function(){
    ng++;
    if(ng>=6&&ok===0&&map.hasLayer(gsiStd)){
      map.removeLayer(gsiStd);osm.addTo(map);
      msg('地理院地図を読み込めないため、OpenStreetMapに切り替えました');
    }
  });
  gsiStd.addTo(map);
  L.control.layers({'地理院 標準':gsiStd,'航空写真':gsiPhoto,'OpenStreetMap':osm},null,{position:'topright'}).addTo(map);
  ZONES.forEach(function(z){
    L.circle([z[1],z[2]],{radius:z[3],color:'#888',weight:1,interactive:false}).bindTooltip(z[0],{permanent:true}).addTo(map);
  });
  HIST.forEach(function(p){
    L.circleMarker([p[0],p[1]],{radius:4,color:'#39f',weight:1,fillOpacity:0.8,interactive:false}).addTo(map);
  });
  map.on('click',function(e){setPoint(e.latlng);});
  if(HAS){setPoint(L.latLng(START[0],START[1]));msg(EDIT?'登録済みの場所を選択中。地図をタップするかピンを動かして変更できます':'現在地を選択中。青い点は過去の駐車位置です');}
}
$('rs').oninput=function(){$('rad').value=this.value;if(circle)circle.setRadius(rad());};
$('rad').oninput=function(){$('rs').value=$('rad').value;if(circle)circle.setRadius(rad());};
$('loc').onclick=function(){msg('現在地を取得中...');Android.locate();};
$('go').onclick=function(){
  var q=$('q').value;
  if(!q||!map)return;
  msg('検索中...');
  fetch('https://nominatim.openstreetmap.org/search?format=json&limit=1&accept-language=ja&q='+encodeURIComponent(q))
    .then(function(r){return r.json();})
    .then(function(j){
      if(j.length){
        var ll=L.latLng(parseFloat(j[0].lat),parseFloat(j[0].lon));
        map.setView(ll,18);setPoint(ll);msg('見つかりました。位置を調整して登録してください');
      }else{msg('見つかりませんでした');}
    })
    .catch(function(){msg('検索できませんでした');});
};
$('del').onclick=function(){Android.deleteZone();};
$('save').onclick=function(){
  if(!marker){msg('先に地図をタップして場所を選んでください');return;}
  var ll=marker.getLatLng();
  Android.save($('name').value,ll.lat,ll.lng,rad(),$('url').value);
};
</script></body></html>
HTMLEOF

echo "== android.jar を探す =="
AJ=""
for f in "$PREFIX/share/aapt/android.jar" \
         "$PREFIX/share/android-sdk/platforms/android-34/android.jar" \
         "$D/android.jar"; do
    if [ -f "$f" ]; then AJ="$f"; break; fi
done
if [ -z "$AJ" ]; then
    for u in "https://github.com/Reginer/aosp-android-jar/raw/main/android-34/android.jar" \
             "https://github.com/Sable/android-platforms/raw/master/android-33/android.jar" \
             "https://github.com/Sable/android-platforms/raw/master/android-30/android.jar"; do
        echo "取得中: $u"
        if curl -fL -o "$D/android.jar" "$u"; then AJ="$D/android.jar"; break; fi
    done
fi
if [ -z "$AJ" ]; then
    echo "android.jar を用意できませんでした。この表示をそのままClaudeに送ってください。"
    exit 1
fi
echo "使用: $AJ"

echo "== ビルド =="
rm -rf obj dexout base.apk aligned.apk
mkdir obj dexout
mkdir -p res/mipmap
if [ -f "$(dirname "$0")/icon.png" ]; then
    cp "$(dirname "$0")/icon.png" res/mipmap/icon.png
else
    cp "$D/icon.png" res/mipmap/icon.png
fi
if aapt2 compile --no-crunch --dir res -o res.zip 2>/dev/null; then
    aapt2 link -o base.apk -I "$AJ" --manifest AndroidManifest.xml -A assets res.zip \
        --min-sdk-version 26 --target-sdk-version 34 \
        --version-code 6 --version-name 1.5
else
    echo "aapt2 compile が使えないため aapt でパッケージします"
    aapt package --no-crunch -f -M AndroidManifest.xml -S res -A assets -I "$AJ" -F base.apk
fi
javac -encoding UTF-8 -source 8 -target 8 -cp "$AJ" \
    -d obj $(find src -name '*.java')
d8 --release --min-api 26 --lib "$AJ" --output dexout $(find obj -name '*.class')
zip -qj base.apk dexout/classes.dex

if command -v zipalign >/dev/null 2>&1; then
    zipalign -f 4 base.apk aligned.apk
else
    cp base.apk aligned.apk
fi

echo "== 署名 =="
if [ ! -f key.jks ]; then
    keytool -genkeypair -keystore key.jks -alias k -keyalg RSA -keysize 2048 \
        -validity 10000 -storepass parking -keypass parking -dname "CN=parking"
fi
apksigner sign --ks key.jks --ks-pass pass:parking --key-pass pass:parking \
    --out parking.apk aligned.apk

cp parking.apk /sdcard/Download/parking.apk
echo "== 完成: $D/parking.apk =="
S1=$(stat -c %s parking.apk)
S2=$(stat -c %s /sdcard/Download/parking.apk)
echo "コピー確認: $S1 / $S2"
echo "インストール画面を開きます(出ない場合は /sdcard/Download/parking.apk をタップ)"
echo "ビルド完了。Download の parking.apk をファイルアプリでタップしてインストールしてください"
