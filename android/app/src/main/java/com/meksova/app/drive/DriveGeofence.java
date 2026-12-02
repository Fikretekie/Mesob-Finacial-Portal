package com.meksova.app.drive;

import android.annotation.SuppressLint;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Build;
import com.google.android.gms.location.Geofence;
import com.google.android.gms.location.GeofencingEvent;
import com.google.android.gms.location.GeofencingRequest;
import com.google.android.gms.location.LocationServices;

/**
 * Android can take minutes to report "driving", sometimes miles into the drive.
 * Leaving the spot where the car was last parked is a second, usually faster
 * signal: a circle around it is watched by Android itself, at little battery cost.
 */
public class DriveGeofence extends BroadcastReceiver {

    private static final String ID = "meksova-parked";
    /** Small enough to notice pulling away, big enough for GPS drift in a parking lot. */
    private static final float RADIUS_M = 150f;

    /** The car is parked at (lat, lng): remember it and watch for leaving. */
    @SuppressLint("MissingPermission")
    static void parked(Context c, double lat, double lng) {
        DrivePrefs.prefs(c).edit()
            .putString("parkLat", String.valueOf(lat))
            .putString("parkLng", String.valueOf(lng))
            .putLong("parkAt", System.currentTimeMillis())
            .apply();
        if (!DrivePrefs.enabled(c) || !DrivePrefs.hasBackgroundLocation(c)) return;
        Geofence fence = new Geofence.Builder()
            .setRequestId(ID)
            .setCircularRegion(lat, lng, RADIUS_M)
            .setExpirationDuration(Geofence.NEVER_EXPIRE)
            .setTransitionTypes(Geofence.GEOFENCE_TRANSITION_EXIT)
            .build();
        GeofencingRequest request = new GeofencingRequest.Builder()
            .setInitialTrigger(0)
            .addGeofence(fence)
            .build();
        try {
            LocationServices.getGeofencingClient(c).addGeofences(request, pending(c));
        } catch (SecurityException ignored) {
            // Location permission taken back: Android's own driving signal still works.
        }
    }

    static void clear(Context c) {
        LocationServices.getGeofencingClient(c).removeGeofences(pending(c));
    }

    private static PendingIntent pending(Context c) {
        // Mutable: Play services adds the geofence event to it.
        int flags = PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= 31 ? PendingIntent.FLAG_MUTABLE : 0);
        return PendingIntent.getBroadcast(c, 4150, new Intent(c, DriveGeofence.class), flags);
    }

    @Override
    public void onReceive(Context context, Intent intent) {
        GeofencingEvent event = GeofencingEvent.fromIntent(intent);
        if (event == null || event.hasError()) return;
        if (event.getGeofenceTransition() != Geofence.GEOFENCE_TRANSITION_EXIT) return;
        leftParking(context);
    }

    /** Pulled away from where the car was parked. One-shot: the next parking sets a new circle. */
    static void leftParking(Context c) {
        clear(c);
        if (!DrivePrefs.enabled(c)) return;
        if (DriveRecorderService.isRunning()) {
            DriveRecorderService.leftParkingWhileRecording(c);
            return;
        }
        DrivePrefs.prefs(c).edit().putLong("leftParkAt", System.currentTimeMillis()).apply();
        DriveEvents.onDriveStart(c, true);
    }
}
