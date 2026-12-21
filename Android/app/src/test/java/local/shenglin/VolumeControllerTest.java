package local.shenglin;

import static uniffi.shenglin_core.QuietDemand.*;

import org.junit.Test;
import static org.junit.Assert.*;

public class VolumeControllerTest {
    static final class Fake implements VolumeController.Port {
        int volume = 12;
        String route = "speaker";
        boolean fixed;
        boolean failNextSet;
        public boolean fixed() { return fixed; }
        VolumeController.Snapshot snapshot;
        public int current() { return volume; }
        public int maximum() { return 15; }
        public String route() { return route; }
        public void set(int value) { if (failNextSet) { failNextSet = false; throw new IllegalStateException("simulated set failure"); } assertNotNull("Persist before changing volume", snapshot); volume = value; }
        public VolumeController.Snapshot load() { return snapshot; }
        public void save(VolumeController.Snapshot value) { snapshot = value; }
    }
    @Test public void unknownRestoresButDemandCanResumeWhenIdle() {
        Fake port = new Fake(); VolumeController volume = new VolumeController(port);
        volume.update(AUTOMATIC, false, 20); assertEquals(3, port.volume);
        volume.update(AUTOMATIC, null, 20); assertEquals(12, port.volume);
        volume.update(AUTOMATIC, false, 20); assertEquals(3, port.volume);
        volume.update(IDLE, false, 20); assertEquals(12, port.volume); assertNull(port.snapshot);
    }
    @Test public void manualAdjustmentOwnsWholeRoundIncludingRenewals() {
        Fake port = new Fake(); VolumeController volume = new VolumeController(port);
        volume.update(AUTOMATIC, false, 20); port.volume = 8;
        volume.update(AUTOMATIC, false, 20); assertEquals(8, port.volume); assertEquals("preservedManualOrRoute", volume.result());
        volume.update(MANUAL, true, 20); volume.update(MANUAL, false, 20); assertEquals(8, port.volume);
        volume.update(IDLE, false, 20); volume.update(AUTOMATIC, false, 20); assertEquals(3, port.volume);
        volume.update(IDLE, false, 20); assertEquals(8, port.volume);
    }
    @Test public void newRoundUsesCurrentVolumeEvenWhenTimerHasNotRun() {
        Fake port = new Fake(); VolumeController volume = new VolumeController(port);
        volume.update(AUTOMATIC, false, 20); port.volume = 8;
        volume.update(AUTOMATIC, false, 20, true);
        assertEquals(3, port.volume);
        volume.update(IDLE, false, 20);
        assertEquals(8, port.volume);
    }
    @Test public void routeChangeDoesNotRestoreOntoNewOutput() {
        Fake port = new Fake(); VolumeController volume = new VolumeController(port);
        volume.update(AUTOMATIC, false, 20); port.route = "headphones"; port.volume = 5;
        volume.update(AUTOMATIC, false, 20); volume.update(IDLE, false, 20);
        assertEquals(5, port.volume); assertNull(port.snapshot);
    }
    @Test public void processRecoveryOnlyRestoresOwnedSnapshot() {
        Fake port = new Fake(); new VolumeController(port).update(AUTOMATIC, false, 20);
        new VolumeController(port).restoreNow(); assertEquals(12, port.volume);
        new VolumeController(port).update(AUTOMATIC, false, 20); port.volume = 7;
        new VolumeController(port).restoreNow(); assertEquals(7, port.volume); assertNull(port.snapshot);
    }
    @Test public void manualChangeWhileProtectedAlsoOwnsRound() {
        Fake port = new Fake(); VolumeController volume = new VolumeController(port);
        volume.update(AUTOMATIC, true, 20); port.volume = 9;
        volume.update(AUTOMATIC, false, 20); assertEquals(9, port.volume);
    }
    @Test public void targetNeverRaisesAlreadyQuietVolume() {
        Fake port = new Fake(); port.volume = 1; VolumeController volume = new VolumeController(port);
        volume.update(AUTOMATIC, false, 50); volume.update(IDLE, false, 50); assertEquals(1, port.volume);
    }
    @Test public void restoredManualRoundRemainsProtectedWithoutFreshLink() {
        Fake port = new Fake(); VolumeController volume = new VolumeController(port);
        volume.update(MANUAL, false, 20); assertEquals(12, port.volume);
        volume.update(MANUAL, false, 20); assertEquals(12, port.volume);
        volume.update(IDLE, false, 20);
        volume.update(AUTOMATIC, false, 20); assertEquals(3, port.volume);
    }
    @Test public void unknownRouteNeverWritesOrDiscardsRecovery() {
        Fake port = new Fake(); VolumeController volume = new VolumeController(port);
        volume.update(AUTOMATIC, false, 20); port.route = null;
        volume.update(IDLE, false, 20); assertEquals(3, port.volume); assertNotNull(port.snapshot);
        assertEquals("outputUnsupported", volume.result());
        port.route = "speaker"; volume.restoreNow(); assertEquals(12, port.volume);
    }
    @Test public void externalChangeDuringProcessDeathIsReportedAsManual() {
        Fake port = new Fake(); new VolumeController(port).update(AUTOMATIC, false, 20);
        port.volume = 7;
        VolumeController restarted = new VolumeController(port); restarted.restoreNow();
        assertEquals("preservedManualOrRoute", restarted.result());
        restarted.update(MANUAL, false, 20); assertEquals(7, port.volume);
    }
    @Test public void fixedVolumeDeviceRejectsControl() {
        Fake port = new Fake(); port.fixed = true;
        VolumeController volume = new VolumeController(port); volume.update(AUTOMATIC, false, 20);
        assertEquals(12, port.volume); assertEquals("outputUnsupported", volume.result());
    }
    @Test public void immediateRecoveryFailureRetainsSnapshotAndRetriesWithoutDucking() {
        Fake port = new Fake(); VolumeController volume = new VolumeController(port);
        volume.update(AUTOMATIC, false, 20); port.failNextSet = true;
        volume.restoreNow(); assertEquals(3, port.volume); assertNotNull(port.snapshot);
        assertEquals("restoreFailed", volume.result());
        volume.update(MANUAL, false, 20);
        assertEquals(12, port.volume); assertNull(port.snapshot);
        volume.update(MANUAL, false, 20); assertEquals(12, port.volume);
    }
}
