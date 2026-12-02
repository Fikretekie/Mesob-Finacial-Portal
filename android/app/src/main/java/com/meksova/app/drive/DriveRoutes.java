package com.meksova.app.drive;

import android.content.Context;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.Signature;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.security.MessageDigest;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.json.JSONObject;

/**
 * Road distance between two points from Google's Routes API, for a long stretch
 * the recorder missed at the start of a drive. The key is restricted to this
 * app, so the request names the app and its signing certificate.
 */
final class DriveRoutes {

    interface Result {
        /** Called on the main thread; meters is -1 when it couldn't be worked out. */
        void done(double meters);
    }

    private static final ExecutorService IO = Executors.newSingleThreadExecutor();

    private DriveRoutes() {}

    static void roadMeters(Context c, double fromLat, double fromLng, double toLat, double toLng, Result result) {
        Context app = c.getApplicationContext();
        Handler main = new Handler(Looper.getMainLooper());
        IO.execute(() -> {
            double meters = -1;
            HttpURLConnection conn = null;
            try {
                String key = FuelStops.placesKey(app);
                String cert = certSha1(app);
                if (!key.isEmpty() && cert != null) {
                    conn = (HttpURLConnection) new URL("https://routes.googleapis.com/directions/v2:computeRoutes").openConnection();
                    conn.setConnectTimeout(10000);
                    conn.setReadTimeout(15000);
                    conn.setRequestMethod("POST");
                    conn.setDoOutput(true);
                    conn.setRequestProperty("Content-Type", "application/json");
                    conn.setRequestProperty("X-Goog-Api-Key", key);
                    conn.setRequestProperty("X-Goog-FieldMask", "routes.distanceMeters");
                    conn.setRequestProperty("X-Android-Package", app.getPackageName());
                    conn.setRequestProperty("X-Android-Cert", cert);
                    String body = "{\"origin\":{\"location\":{\"latLng\":{\"latitude\":" + fromLat + ",\"longitude\":" + fromLng + "}}},"
                        + "\"destination\":{\"location\":{\"latLng\":{\"latitude\":" + toLat + ",\"longitude\":" + toLng + "}}},"
                        + "\"travelMode\":\"DRIVE\"}";
                    try (OutputStream out = conn.getOutputStream()) {
                        out.write(body.getBytes("UTF-8"));
                    }
                    if (conn.getResponseCode() == 200) {
                        StringBuilder sb = new StringBuilder();
                        try (BufferedReader r = new BufferedReader(new InputStreamReader(conn.getInputStream(), "UTF-8"))) {
                            String line;
                            while ((line = r.readLine()) != null) sb.append(line);
                        }
                        meters = new JSONObject(sb.toString()).getJSONArray("routes").getJSONObject(0).getDouble("distanceMeters");
                    }
                }
            } catch (Exception ignored) {
                // No network, or the Routes API isn't enabled for the key: the straight line stands.
            } finally {
                if (conn != null) conn.disconnect();
            }
            double answer = meters;
            main.post(() -> result.done(answer));
        });
    }

    /** "692A6E…": the SHA-1 of the certificate this app is signed with. */
    @SuppressWarnings("deprecation")
    private static String certSha1(Context c) {
        try {
            PackageManager pm = c.getPackageManager();
            Signature[] sigs;
            if (Build.VERSION.SDK_INT >= 28) {
                PackageInfo pi = pm.getPackageInfo(c.getPackageName(), PackageManager.GET_SIGNING_CERTIFICATES);
                sigs = pi.signingInfo.getApkContentsSigners();
            } else {
                sigs = pm.getPackageInfo(c.getPackageName(), PackageManager.GET_SIGNATURES).signatures;
            }
            byte[] digest = MessageDigest.getInstance("SHA-1").digest(sigs[0].toByteArray());
            StringBuilder hex = new StringBuilder();
            for (byte b : digest) hex.append(String.format("%02X", b));
            return hex.toString();
        } catch (Exception e) {
            return null;
        }
    }
}
