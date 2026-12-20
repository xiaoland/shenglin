package local.shenglin.core;
import uniffi.shenglin_core.RustPairingInitiator;
import uniffi.shenglin_core.RustPairingResponder;
import static uniffi.shenglin_core.Shenglin_coreKt.*;

import java.io.*;
import java.util.Base64;
import org.json.*;

/** Host-only driver: each stdout line is a frame or a final authenticated result. */
public final class InteropMain {
    public static void main(String[] args) throws Exception {
        BufferedReader input = new BufferedReader(new InputStreamReader(System.in, java.nio.charset.StandardCharsets.UTF_8));
        String peerName = System.getenv().getOrDefault("SHENGLIN_TEST_PEER_NAME", "互操作设备");
        int version = args.length > 2 ? Integer.parseInt(args[2]) : 4;
        String platform = version == 4 ? "android" : null;
        long now = System.currentTimeMillis() / 1000;
        if (args[0].equals("initiator")) {
            try (var pairing = new RustPairingInitiator("004219", peerName, platform, now)) {
                emit(new JSONObject(encodePairing(pairing.startFrame())));
                emit(new JSONObject(encodePairing(pairing.receiveOffer(decodePairing(input.readLine()), now))));
                byte[] key = pairing.receiveFinish(decodePairing(input.readLine()), now);
                result(key, pairing.peerPlatform());
            }
        } else {
            try (var pairing = new RustPairingResponder(decodePairing(input.readLine()), "004219", peerName, "Android", platform, now)) {
                emit(new JSONObject(encodePairing(pairing.offerFrame())));
                emit(new JSONObject(encodePairing(pairing.receiveConfirm(decodePairing(input.readLine()), now))));
                result(pairing.confirmedKey(), pairing.peerPlatform());
            }
        }
    }
    private static void result(byte[] key, String peerPlatform) throws Exception {
        String nonce = Base64.getEncoder().encodeToString(new byte[16]);
        emit(new JSONObject().put("result", "ok").put("proof", authenticationSign("interop", key))
                .put("peerPlatform", peerPlatform)
                .put("stateSignature", TestRecords.update("initiator", 42, true, true, 2000000000L, 200, key).getSignature())
                .put("ackSignature", TestRecords.ack("responder", 42, true, "protectedLocal", 200, key).getSignature())
                .put("serviceName", serviceName(key))
                .put("wifiProof", wifiProofSign("initiator", nonce, key))
                .put("networkMediumWifiProof", networkMediumProofSign("initiator", nonce, "wifi", key))
                .put("networkMediumEthernetProof", networkMediumProofSign("initiator", nonce, "ethernet", key)));
    }
    private static void emit(JSONObject o) { System.out.println(o.toString()); System.out.flush(); }
}
