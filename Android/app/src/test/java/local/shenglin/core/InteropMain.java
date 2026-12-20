package local.shenglin.core;
import static uniffi.shenglin_core.Shenglin_coreKt.*;

import java.io.*;
import org.json.*;

/** Host-only driver: each stdout line is a frame or a final authenticated result. */
public final class InteropMain {
    public static void main(String[] args) throws Exception {
        BufferedReader input = new BufferedReader(new InputStreamReader(System.in, java.nio.charset.StandardCharsets.UTF_8));
        String peerName = System.getenv().getOrDefault("SHENGLIN_TEST_PEER_NAME", "互操作设备");
        int version = args.length > 2 ? Integer.parseInt(args[2]) : 4;
        long now = System.currentTimeMillis() / 1000;
        if (args[0].equals("initiator")) {
            try (Pairing.Initiator pairing = new Pairing.Initiator("004219", peerName, now, version)) {
                emit(new JSONObject(encodePairing(pairing.startFrame())));
                emit(new JSONObject(encodePairing(pairing.receiveOffer(decodePairing(input.readLine()), now))));
                byte[] key = pairing.receiveFinish(decodePairing(input.readLine()), now);
                result(key, pairing.getPeerPlatform());
            }
        } else {
            try (Pairing.Responder pairing = new Pairing.Responder(decodePairing(input.readLine()), "004219", peerName, now, version)) {
                emit(new JSONObject(encodePairing(pairing.offerFrame())));
                emit(new JSONObject(encodePairing(pairing.receiveConfirm(decodePairing(input.readLine()), now))));
                result(pairing.confirmedKey(), pairing.getPeerPlatform());
            }
        }
    }
    private static void result(byte[] key, String peerPlatform) throws JSONException {
        emit(new JSONObject().put("result", "ok").put("proof", Crypto.sign("interop", key))
                .put("peerPlatform", peerPlatform)
                .put("stateSignature", TestRecords.update("initiator", 42, true, true, 2000000000L, 200, key).getSignature())
                .put("ackSignature", TestRecords.ack("responder", 42, true, "protectedLocal", 200, key).getSignature())
                .put("serviceName", Crypto.serviceName(key))
                .put("wifiProof", Crypto.wifiProof("initiator", Crypto.base64(new byte[16]), key))
                .put("networkMediumWifiProof", Crypto.networkMediumProof("initiator", Crypto.base64(new byte[16]), "wifi", key))
                .put("networkMediumEthernetProof", Crypto.networkMediumProof("initiator", Crypto.base64(new byte[16]), "ethernet", key)));
    }
    private static void emit(JSONObject o) { System.out.println(o.toString()); System.out.flush(); }
}
