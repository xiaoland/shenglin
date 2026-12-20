package local.shenglin.core;
import uniffi.shenglin_core.DemandLedger;
import uniffi.shenglin_core.QuietTransition;
import uniffi.shenglin_core.RustPairingFrame;
import uniffi.shenglin_core.RustNameClaim;
import uniffi.shenglin_core.RustPairingInitiator;
import uniffi.shenglin_core.RustPairingResponder;
import static uniffi.shenglin_core.Shenglin_coreKt.*;

import java.util.*;
import java.util.concurrent.*;

/** Run with java -ea; no Android runtime or test framework required. */
public final class CoreSelfTest {
    private static void check(boolean value) { if (!value) throw new AssertionError(); }
    private interface Operation { void run() throws Exception; }
    private static void fails(Operation action) { try { action.run(); } catch (Exception expected) { return; } throw new AssertionError("Expected rejection"); }
    public static void main(String[] args) throws Exception {
        byte[] key = new byte[32]; Arrays.fill(key, (byte) 7);
        check(authenticationSign("The quick brown fox jumps over the lazy dog", "key".getBytes(java.nio.charset.StandardCharsets.UTF_8)).equals("97yD9DBThCSxMpjmqm+xQ+9NWaFJRhdZl0edvC0aPNg="));
        DemandLedger ledger = new DemandLedger();
        var first = TestRecords.update("initiator", 1, true, true, 125, 100, key);
        check(ledger.accept(first,"peer","initiator",key,100,true).getTransition() == QuietTransition.Started.INSTANCE);
        check(!ledger.accept(first,"peer","initiator",key,105,true).getAccepted());
        check(ledger.accept(TestRecords.update("initiator",2,false,false,130,100,key),"peer","initiator",key,110,true).getAccepted());
        check(TestRecords.count(ledger,119) == 1); check(ledger.expire(120).getTransition().equals(new QuietTransition.Ended(false)));
        check(!ledger.accept(first,"peer","initiator",key,100,true).getAccepted());
        check(!validUpdate(TestRecords.update("initiator",3,true,true,126,100,key),key,"initiator",100));
        var invalid = TestRecords.update("initiator",3,true,true,120,501,key);
        check(!validUpdate(invalid,key,"initiator",100));
        try { decodeUpdate(encodeUpdate(invalid)); throw new AssertionError("Invalid target accepted"); }
        catch (uniffi.shenglin_core.CoreException.InvalidMessage expected) {}
        check(!validUpdate(TestRecords.update("initiator",3,true,true,120,100,key),key,"responder",100));
        check(ledger.accept(TestRecords.update("initiator",Long.MIN_VALUE,true,true,150,100,key),"peer","initiator",key,130,true).getAccepted());
        ledger.takeOver(131); check(ledger.stopResponding("peer",132).getTransition().equals(new QuietTransition.Ended(true)));
        DemandLedger restored = new DemandLedger(); restored.loadSnapshot(ledger.snapshot());
        check(TestRecords.count(restored,130) == 0);
        check(!restored.accept(TestRecords.update("initiator",Long.MIN_VALUE,true,true,150,100,key),"peer","initiator",key,130,true).getAccepted());
        DemandLedger active = new DemandLedger();
        active.accept(TestRecords.update("initiator", 1, true, true, 220, 100, key), "first", "initiator", key, 200,true);
        active.accept(TestRecords.update("responder", 1, true, true, 225, 100, key), "second", "responder", key, 205,true);
        active.takeOver(206);
        DemandLedger restarted = new DemandLedger();
        restarted.restore(active.snapshot(), 210);
        check(restarted.snapshot().getManualTakeover() && TestRecords.count(restarted,210) == 2);
        check(restarted.expire(220).getTransition() == QuietTransition.Updated.INSTANCE && restarted.snapshot().getManualTakeover());
        check(restarted.expire(225).getTransition().equals(new QuietTransition.Ended(true)) && !restarted.snapshot().getManualTakeover());
        restarted.restore(active.snapshot(), 225);
        check(TestRecords.count(restarted,225) == 0 && !restarted.snapshot().getManualTakeover());
        Long observed = spaceLease(null, spacePredicate(true, true, true), 100);
        check(observed != null && spaceLease(observed, false, 119) != null && spaceLease(observed, false, 120) == null);
        for (boolean both : new boolean[] {false, true}) {
            for (boolean ble : new boolean[] {false, true}) for (boolean wifi : new boolean[] {false, true}) {
                check(spacePredicate(both, ble, wifi) == (both ? ble && wifi : ble || wifi));
            }
        }
        check(spaceLease(null, false, 301) == null);
        RustNameClaim claim = signName("  我的设备\n",key); check(validName(claim, key));
        check(!validName(new RustNameClaim("假的",claim.getSignature()), key));
        for (int version : new int[] {3, 4}) {
            String platform = version == 4 ? "android" : null;
            try (var a = new RustPairingInitiator("123456", "Android A", platform, 100);
                 var b = new RustPairingResponder(a.startFrame(), "123456", "Android B", "Android", platform, 100)) {
                RustPairingFrame confirm = a.receiveOffer(b.offerFrame(),101);
                byte[] agreed = a.receiveFinish(b.receiveConfirm(confirm,102),103);
                check(Arrays.equals(agreed,b.confirmedKey())); fails(() -> a.receiveFinish(b.offerFrame(),104));
            }
        }
        try (var a = new RustPairingInitiator("123456", "A", "android", 100);
             var b = new RustPairingResponder(a.startFrame(), "654321", "B", "Android", "android", 100)) {
            RustPairingFrame confirm = a.receiveOffer(b.offerFrame(),101); fails(() -> b.receiveConfirm(confirm,102));
        }
        try (var a = new RustPairingInitiator("123456", "A", "android", 100);
             var b = new RustPairingResponder(a.startFrame(), "123456", "B", "Android", "android", 100)) {
            RustPairingFrame f = b.offerFrame();
            RustPairingFrame altered = new RustPairingFrame(4,f.getKind(),f.getSession(),f.getMessage(),f.getName(),f.getProof(),f.getPairingMode(),"mac");
            RustPairingFrame confirm = a.receiveOffer(altered,101); fails(() -> b.receiveConfirm(confirm,102));
        }
        try (var a = new RustPairingInitiator("123456", "A", "android", 100);
             var b = new RustPairingResponder(a.startFrame(), "123456", "B", "Android", "android", 100)) { fails(() -> a.receiveOffer(b.offerFrame(),190)); }
        var serialized = TestRecords.update("initiator", 42, true, true, 120, 100, key);
        check(validUpdate(decodeUpdate(encodeUpdate(serialized)),key, "initiator", 100));
        org.json.JSONObject malformed = new org.json.JSONObject(encodeUpdate(serialized)).put("known", "true");
        try { decodeUpdate(malformed.toString()); throw new AssertionError("String boolean accepted"); } catch (Exception expected) {}
        malformed = new org.json.JSONObject(encodeUpdate(serialized)).put("revision", -1);
        try { decodeUpdate(malformed.toString()); throw new AssertionError("Negative revision accepted"); } catch (Exception expected) {}
        malformed = new org.json.JSONObject(encodeUpdate(serialized)).put("validUntil", 120.5);
        try { decodeUpdate(malformed.toString()); throw new AssertionError("Fractional timestamp accepted"); } catch (Exception expected) {}
        networkMediumProofs(key);
        concurrentCancellation();
        System.out.println("CoreSelfTest passed");
    }
    private static void networkMediumProofs(byte[] key) throws Exception {
        String nonce = Base64.getEncoder().encodeToString(new byte[16]);
        byte[] nextChallenge = new byte[16]; nextChallenge[0] = 1;
        String identity = wifiProofSign("initiator", nonce, key);
        for (String medium : new String[] {"wifi", "ethernet"}) {
            String proof = networkMediumProofSign("initiator", nonce, medium, key);
            check(networkMediumProofValid(proof, "initiator", nonce, medium, key));
            check(!networkMediumProofValid(proof, "responder", nonce, medium, key));
            check(!networkMediumProofValid(proof, "initiator", Base64.getEncoder().encodeToString(nextChallenge), medium, key));
            check(!networkMediumProofValid(proof, "initiator", nonce, medium.equals("wifi") ? "ethernet" : "wifi", key));
            fails(() -> networkMediumProofValid(proof, "initiator", nonce, null, key));
            check(!networkMediumProofValid(proof, "initiator", nonce, "cellular", key));
            check(!networkMediumProofValid(proof, "initiator", "invalid", medium, key));
            fails(() -> networkMediumProofValid(null, "initiator", nonce, medium, key));
            check(!networkMediumProofValid(identity, "initiator", nonce, medium, key));
            check(!wifiProofValid(proof, "initiator", nonce, key));
        }
        fails(() -> networkMediumProofSign("initiator", nonce, "cellular", key));
        fails(() -> networkMediumProofSign("initiator", nonce, null, key));
        // Optional medium claims never replace or weaken the existing identity proof.
        check(wifiProofValid(identity, "initiator", nonce, key));
        fails(() -> networkMediumProofValid(null, "initiator", nonce, null, key));
    }
    private static void concurrentCancellation() throws Exception {
        ExecutorService workers = Executors.newFixedThreadPool(2);
        try {
            for (int i = 0; i < 100; i++) {
                try (var a = new RustPairingInitiator("123456", "A", "android", 100);
                     var b = new RustPairingResponder(a.startFrame(), "123456", "B", "Android", "android", 100)) {
                    RustPairingFrame offer = b.offerFrame();
                    race(workers, () -> a.receiveOffer(offer, 101), a::close);
                    fails(() -> a.receiveOffer(offer, 101));
                    fails(a::startFrame);
                }
                try (var a = new RustPairingInitiator("123456", "A", "android", 100);
                     var b = new RustPairingResponder(a.startFrame(), "123456", "B", "Android", "android", 100)) {
                    RustPairingFrame confirm = a.receiveOffer(b.offerFrame(), 101);
                    race(workers, () -> b.receiveConfirm(confirm, 102), b::close);
                    fails(b::confirmedKey);
                    fails(() -> b.receiveConfirm(confirm, 102));
                    fails(b::offerFrame);
                }
            }
        } finally { workers.shutdownNow(); }
    }
    private static void race(ExecutorService workers, Operation receive, Runnable cancel) throws Exception {
        CountDownLatch start = new CountDownLatch(1);
        Future<?> operation = workers.submit(() -> {
            await(start);
            try { receive.run(); } catch (Exception cancelled) { }
        });
        Future<?> cancellation = workers.submit(() -> { await(start); cancel.run(); });
        start.countDown();
        operation.get(10, TimeUnit.SECONDS);
        cancellation.get(10, TimeUnit.SECONDS);
    }
    private static void await(CountDownLatch latch) {
        try { latch.await(); } catch (InterruptedException e) { Thread.currentThread().interrupt(); throw new AssertionError(e); }
    }
    private static byte[] hexBytes(String s) { byte[] b = new byte[s.length()/2]; for (int i=0;i<b.length;i++) b[i]=(byte)Integer.parseInt(s.substring(i*2,i*2+2),16); return b; }
    private static String hex(byte[] b) { StringBuilder s = new StringBuilder(); for(byte v:b)s.append(String.format("%02x",v & 255));return s.toString(); }
}
