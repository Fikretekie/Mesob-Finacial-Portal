package com.meksova.app.drive;

import android.annotation.SuppressLint;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.location.Location;
import android.os.Build;
import android.os.IBinder;
import android.os.Looper;
import androidx.annotation.NonNull;
import androidx.core.content.ContextCompat;
import com.google.android.gms.location.FusedLocationProviderClient;
import com.google.android.gms.location.LocationCallback;
import com.google.android.gms.location.LocationRequest;
import com.google.android.gms.location.LocationResult;
import com.google.android.gms.location.LocationServices;
import com.google.android.gms.location.Priority;
import java.util.UUID;
import org.json.JSONArray;
import org.json.JSONObject;

/**
 * Records one drive in the background (started when Android reports the user
 * got into a vehicle). Same accuracy / jitter filters as the Mileage Tracker.
 * The in-progress drive is persisted on every point so a killed process loses
 * nothing: the next drive end finishes it from storage.
 */
public class DriveRecorderService extends Service {

    private static final float MAX_ACCURACY_M = 50f;
    private static final float MIN_STEP_M = 8f;
    /** One saved point per this many meters — enough to split miles by state. */
    private static final float SAMPLE_EVERY_M = 400f;
    private static final float STATIONARY_RADIUS_M = 40f;
    /** Parked this long with no "left vehicle" event: treat the drive as over. */
    private static final long STATIONARY_END_MS = 12 * 60 * 1000;
    private static final double MIN_DRIVE_MILES = 0.5;
    private static final double METERS_PER_MILE = 1609.344;
    /** Faster than this (about 20 mph) can only be driving, not walking. */
    private static final float DRIVING_SPEED_MPS = 9f;
    /** A drive started by leaving the parking spot that never got this fast was someone walking away. */
    private static final float WALKING_MAX_MPS = 4.5f;
    /** Missed miles are filled in only up to this far: further, the phone may have travelled another way. */
    private static final double GAP_MAX_M = 48000;
    /** From this far, ask Google for the road distance instead of a straight line. */
    private static final double GAP_ROAD_FROM_M = 3200;
    /** Leaving the parking spot and recording starting this far apart can't be the same drive. */
    private static final long GAP_WINDOW_MS = 20 * 60 * 1000;
    /** Slower than this (about 7 mph) counts as stopped when deciding to split a drive. */
    private static final float STOPPED_SPEED_MPS = 3f;

    private static DriveRecorderService instance;

    private FusedLocationProviderClient client;
    private JSONObject active;
    private Location last;
    private Location lastSample;
    private Location anchor;
    private long anchorAt;
    private boolean fuelChecked;
    private double notifiedMiles;
    private float lastSpeed;
    private long lastFixAt;
    /** Where the car was parked, when this drive started late enough to need filling in. */
    private Location gapFrom;
    private long stoppedFor;

    static void start(Context c) {
        ContextCompat.startForegroundService(c, new Intent(c, DriveRecorderService.class));
    }

    static boolean isRunning() {
        return instance != null;
    }

    /** Car left: save the drive. Also finishes a drive left over from a killed process. */
    static void finishCurrent(Context c) {
        if (instance != null) {
            instance.finish(true);
        } else {
            finalizeStored(c);
        }
    }

    /**
     * Trucking: end this piece and start the next without stopping the recorder.
     * Android may not report a new drive when they pull away again (from a fuel
     * stop, say), so stopping here could lose real truck miles.
     */
    static void splitIfStopped(Context c) {
        if (instance != null) instance.split();
    }

    private void split() {
        if (active == null || lastSpeed > STOPPED_SPEED_MPS || active.optDouble("miles", 0) < MIN_DRIVE_MILES) return;
        if (last != null && (lastSample == null || lastSample.distanceTo(last) > 0)) addPoint(last);
        persist();
        last = null;
        lastSample = null;
        anchor = null;
        fuelChecked = false;
        notifiedMiles = 0;
        begin();
        DriveNotify.post(this, DriveNotify.ID_RECORDING, DriveNotify.recording(this, 0));
    }

    static long currentStartedAt() {
        return instance != null && instance.active != null ? instance.active.optLong("startedAt", 0) : 0;
    }

    /** Android confirmed this is driving, not someone walking out of the parking spot. */
    static void confirmDriving(Context c) {
        if (instance == null || instance.active == null) return;
        try {
            instance.active.put("confirmed", true);
        } catch (Exception ignored) {
            // A put on an existing object can't fail.
        }
        instance.persist();
    }

    /** Its buttons changed (rideshare: the shift was started or declined). */
    static void refreshNotification(Context c) {
        if (instance != null && instance.active != null) {
            DriveNotify.post(c, DriveNotify.ID_RECORDING, DriveNotify.recording(c, instance.active.optDouble("miles", 0)));
        }
    }

    /** Rideshare chose Personal as they drove: keep the miles (for Undo), but they won't count. */
    static void markPersonal(Context c) {
        if (instance != null && instance.active != null) {
            try {
                instance.active.put("personal", true);
            } catch (Exception ignored) {
                // Then it just gets asked about when it ends.
            }
            instance.persist();
        } else {
            DrivePrefs.prefs(c).edit().putBoolean("nextDrivePersonal", true).apply();
        }
    }

    /** "Personal, don't log" or a hand-started trip took over. */
    static void discardCurrent(Context c) {
        if (instance != null) {
            instance.finish(false);
        } else {
            DrivePrefs.prefs(c).edit().remove("active").apply();
        }
        DriveNotify.cancel(c, DriveNotify.ID_RECORDING);
    }

    @Override
    public void onCreate() {
        super.onCreate();
        instance = this;
        client = LocationServices.getFusedLocationProviderClient(this);
    }

    @SuppressLint("MissingPermission")
    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        try {
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(DriveNotify.ID_RECORDING, DriveNotify.recording(this, 0), ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION);
            } else {
                startForeground(DriveNotify.ID_RECORDING, DriveNotify.recording(this, 0));
            }
        } catch (Exception e) {
            // Not allowed to start from the background right now (or permission revoked).
            stopSelf();
            return START_NOT_STICKY;
        }
        if (active == null) begin();
        return START_NOT_STICKY;
    }

    @SuppressLint("MissingPermission")
    private void begin() {
        finalizeStored(this, -1);
        boolean continues = DrivePrefs.prefs(this).getBoolean("keepRecording", false);
        boolean personal = DrivePrefs.prefs(this).getBoolean("nextDrivePersonal", false);
        boolean fromParking = DrivePrefs.prefs(this).getBoolean("fromParking", false);
        DrivePrefs.prefs(this).edit().remove("keepRecording").remove("nextDrivePersonal").remove("fromParking").apply();
        active = new JSONObject();
        try {
            active.put("id", UUID.randomUUID().toString());
            active.put("startedAt", System.currentTimeMillis());
            active.put("miles", 0);
            active.put("points", new JSONArray());
            if (continues) active.put("continues", true);
            if (personal) active.put("personal", true);
            // Started by Android's driving signal, a button or a manual trip: known to be driving.
            if (!fromParking) active.put("confirmed", true);
        } catch (Exception ignored) {
            // put() on fresh keys can't fail.
        }
        gapFrom = missedStart(this);
        persist();
        DriveWidget.refresh(this);
        if (!DrivePrefs.hasBackgroundLocation(this)) {
            finish(false);
            return;
        }
        // No minimum distance: updates must keep coming while parked so a
        // fuel stop (or the end of the drive) can be noticed.
        LocationRequest req = new LocationRequest.Builder(Priority.PRIORITY_HIGH_ACCURACY, 5000).build();
        client.requestLocationUpdates(req, callback, Looper.getMainLooper());
    }

    private final LocationCallback callback = new LocationCallback() {
        @Override
        public void onLocationResult(@NonNull LocationResult result) {
            for (Location loc : result.getLocations()) onLocation(loc);
        }
    };

    private void onLocation(Location loc) {
        if (active == null || !loc.hasAccuracy() || loc.getAccuracy() > MAX_ACCURACY_M) return;
        long now = System.currentTimeMillis();
        // Some fixes carry no speed: work it out from the last one.
        float measured = loc.hasSpeed() ? loc.getSpeed()
            : last != null && now > lastFixAt ? last.distanceTo(loc) / ((now - lastFixAt) / 1000f) : 0;
        lastSpeed = measured;
        lastFixAt = now;
        if (measured > active.optDouble("maxSpeed", 0)) {
            try {
                active.put("maxSpeed", measured);
            } catch (Exception ignored) {
                // Unreachable for a double.
            }
            // Started by leaving the parking spot: this fast, it's a drive, so ask about it now.
            if (measured >= DRIVING_SPEED_MPS && !active.optBoolean("confirmed", false)) {
                confirmDriving(this);
                DriveShift.askAboutDrive(this);
            }
        }
        if (gapFrom != null) fillMissedStart(loc);

        if (last != null) {
            float step = last.distanceTo(loc);
            if (step < MIN_STEP_M) {
                checkStationary(loc, now);
                return;
            }
            DrivePrefs.prefs(this).edit().putLong("lastMovedAt", now).apply();
            double miles = active.optDouble("miles", 0) + step / METERS_PER_MILE;
            try {
                active.put("miles", miles);
            } catch (Exception ignored) {
                // Unreachable for a double.
            }
            if (miles - notifiedMiles >= 0.5) {
                notifiedMiles = miles;
                DriveNotify.post(this, DriveNotify.ID_RECORDING, DriveNotify.recording(this, miles));
            }
        }
        last = loc;
        if (lastSample == null || lastSample.distanceTo(loc) >= SAMPLE_EVERY_M) {
            addPoint(loc);
            lastSample = loc;
        }
        checkStationary(loc, now);
        persist();
    }

    /** Fuel and store stops happen mid-drive too: 3 minutes parked in one spot gets a lookup. */
    private void checkStationary(Location loc, long now) {
        if (anchor == null || anchor.distanceTo(loc) > STATIONARY_RADIUS_M) {
            anchor = loc;
            anchorAt = now;
            fuelChecked = false;
            return;
        }
        long parked = now - anchorAt;
        if (!fuelChecked && parked >= FuelStops.DWELL_MS && DrivePrefs.stopChecks(this)) {
            fuelChecked = true;
            FuelStops.checkAsync(this, loc.getLatitude(), loc.getLongitude(), null);
        }
        if (parked >= (DrivePrefs.dailyReview(this) ? DriveDay.STOP_ASK_MS : STATIONARY_END_MS)) {
            stoppedFor = parked;
            finish(true);
        }
    }

    /**
     * The parking spot, if this drive started late: the car left it recently (the
     * parking circle saw it go) but recording only began now.
     */
    private static Location missedStart(Context c) {
        android.content.SharedPreferences p = DrivePrefs.prefs(c);
        long leftAt = p.getLong("leftParkAt", 0);
        p.edit().remove("leftParkAt").apply();
        if (System.currentTimeMillis() - leftAt > GAP_WINDOW_MS) return null;
        return parkSpot(c);
    }

    private static Location parkSpot(Context c) {
        android.content.SharedPreferences p = DrivePrefs.prefs(c);
        try {
            Location spot = new Location("parked");
            spot.setLatitude(Double.parseDouble(p.getString("parkLat", "")));
            spot.setLongitude(Double.parseDouble(p.getString("parkLng", "")));
            return spot;
        } catch (Exception e) {
            return null;
        }
    }

    /**
     * The parking circle saw the car leave only after Android's driving signal had
     * already started this recording: the stretch before it is just as missing.
     */
    static void leftParkingWhileRecording(Context c) {
        DriveRecorderService s = instance;
        if (s == null || s.active == null || s.active.has("gapMiles")) return;
        if (System.currentTimeMillis() - s.active.optLong("startedAt", 0) > GAP_WINDOW_MS) return;
        Location from = parkSpot(c);
        if (from == null) return;
        JSONArray points = s.active.optJSONArray("points");
        if (points == null || points.length() == 0) {
            s.gapFrom = from; // No fix yet: the first one fills it.
            return;
        }
        Location first = new Location("first");
        first.setLatitude(points.optJSONArray(0).optDouble(0));
        first.setLongitude(points.optJSONArray(0).optDouble(1));
        s.gapFrom = from;
        s.fillMissedStart(first);
    }

    /** First fix of a late start: add the stretch from the parking spot, which was driven but not recorded. */
    private void fillMissedStart(Location loc) {
        Location from = gapFrom;
        gapFrom = null;
        double gap = from.distanceTo(loc);
        if (gap < 100 || gap > GAP_MAX_M) return;
        String id = active.optString("id");
        try {
            active.put("miles", active.optDouble("miles", 0) + gap / METERS_PER_MILE);
            active.put("gapMiles", Math.round(gap / METERS_PER_MILE * 100) / 100.0);
            active.put("gapSource", "line");
            JSONArray p = new JSONArray();
            p.put(Math.round(from.getLatitude() * 1e5) / 1e5);
            p.put(Math.round(from.getLongitude() * 1e5) / 1e5);
            // The parking spot goes first: the route starts there.
            JSONArray old = active.optJSONArray("points");
            JSONArray points = new JSONArray().put(p);
            for (int i = 0; old != null && i < old.length(); i++) points.put(old.get(i));
            active.put("points", points);
        } catch (Exception ignored) {
            return;
        }
        persist();
        if (gap < GAP_ROAD_FROM_M) return;
        // A straight line undercounts a long stretch: use the road distance if Google gives one.
        DriveRoutes.roadMeters(this, from.getLatitude(), from.getLongitude(), loc.getLatitude(), loc.getLongitude(), road -> {
            if (active == null || !id.equals(active.optString("id")) || road <= gap || road > gap * 2.5) return;
            try {
                active.put("miles", active.optDouble("miles", 0) + (road - gap) / METERS_PER_MILE);
                active.put("gapMiles", Math.round(road / METERS_PER_MILE * 100) / 100.0);
                active.put("gapSource", "road");
            } catch (Exception ignored) {
                return;
            }
            persist();
        });
    }

    private void addPoint(Location loc) {
        JSONArray points = active.optJSONArray("points");
        if (points == null) return;
        JSONArray p = new JSONArray();
        try {
            p.put(Math.round(loc.getLatitude() * 1e5) / 1e5);
            p.put(Math.round(loc.getLongitude() * 1e5) / 1e5);
        } catch (Exception ignored) {
            return;
        }
        points.put(p);
    }

    private void persist() {
        if (active != null) DrivePrefs.prefs(this).edit().putString("active", active.toString()).apply();
    }

    private void finish(boolean save) {
        if (client != null) client.removeLocationUpdates(callback);
        if (active != null && last != null && (lastSample == null || lastSample.distanceTo(last) > 0)) addPoint(last);
        if (save) {
            persist();
            finalizeStored(this, stoppedFor);
        } else {
            DrivePrefs.prefs(this).edit().remove("active").apply();
        }
        active = null;
        stopForeground(true);
        stopSelf();
    }

    /** Moves the stored in-progress drive to the review list (or drops it if too short). */
    private static void finalizeStored(Context c) {
        finalizeStored(c, 0);
    }

    /** stoppedFor: see DriveDay.pieceEnded. */
    private static void finalizeStored(Context c, long stoppedFor) {
        String raw = DrivePrefs.prefs(c).getString("active", null);
        DrivePrefs.prefs(c).edit().remove("active").apply();
        if (raw == null) return;
        try {
            JSONObject drive = new JSONObject(raw);
            // Before the minimum-miles check: a short hop can still end at a pump.
            JSONArray points = drive.optJSONArray("points");
            if (points != null && points.length() > 0 && DrivePrefs.stopChecks(c)) {
                JSONArray end = points.getJSONArray(points.length() - 1);
                FuelStops.scheduleCheck(c, end.getDouble(0), end.getDouble(1));
                DriveGeofence.parked(c, end.getDouble(0), end.getDouble(1));
            }
            // Left the parking spot on foot: never confirmed as driving, never driving speed.
            boolean walkedAway = !drive.optBoolean("confirmed", false) && drive.optDouble("maxSpeed", 0) < WALKING_MAX_MPS;
            boolean kept = drive.optDouble("miles", 0) >= MIN_DRIVE_MILES && !walkedAway;
            DriveDay.pieceEnded(c, stoppedFor, kept);
            DriveShift.driveEnded(c);
            if (!kept) return;
            drive.put("miles", Math.round(drive.optDouble("miles") * 100) / 100.0);
            drive.put("endedAt", System.currentTimeMillis());
            drive.put("type", JSONObject.NULL);
            if (DrivePrefs.trucking(c)) {
                // No alert per piece and no "always business" rules: the car can leave the
                // same yard. It waits for the daily list unless Bluetooth says which vehicle.
                String vehicle = DriveVehicle.during(c, drive.optLong("startedAt"), drive.optLong("endedAt"));
                if (vehicle != null) drive.put("vehicle", vehicle);
                if (points != null && points.length() > 0) {
                    JSONArray stop = points.getJSONArray(points.length() - 1);
                    if (FuelStops.recentFuelStopNear(c, stop.getDouble(0), stop.getDouble(1))) drive.put("endedAtFuel", true);
                }
                DriveStore.add(c, drive);
                if (DriveVehicle.TRUCK.equals(vehicle)) DriveStore.classify(c, drive.getString("id"), "business");
                return;
            }
            String rule = DriveShift.on(c) ? DrivePrefs.str(c, "shiftRule", "On shift") : DriveRules.match(c, drive);
            if (DriveShift.on(c) && !drive.optBoolean("personal", false)) DriveShift.driveCounted(c, drive.optDouble("miles", 0));
            if (DrivePrefs.rideshare(c)) {
                // No alert per drive: several an hour on a busy shift. Answers come after a long stop.
                boolean personal = drive.optBoolean("personal", false);
                if (rule != null && !personal) drive.put("ruleNote", rule);
                DriveStore.add(c, drive);
                String id = drive.getString("id");
                if (personal) DriveStore.classify(c, id, "personal");
                else if (rule != null) DriveStore.classify(c, id, "business");
                DrivePrefs.prefs(c).edit()
                    .putString("lastPieceId", id)
                    .putFloat("lastPieceMiles", (float) drive.optDouble("miles", 0))
                    .apply();
                return;
            }
            if (rule != null) {
                // A business rule matched: logged without asking, Personal still one tap away.
                drive.put("ruleNote", rule);
                DriveStore.add(c, drive);
                DriveStore.classify(c, drive.getString("id"), "business");
                DriveNotify.autoBusiness(c, drive, rule);
            } else {
                DriveStore.add(c, drive);
                DriveNotify.classify(c, drive);
            }
        } catch (Exception ignored) {
            // Corrupt leftover — nothing worth saving.
        }
    }

    @Override
    public void onDestroy() {
        if (client != null) client.removeLocationUpdates(callback);
        instance = null;
        DriveWidget.refresh(this);
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
