package io.qoinly.zigui;

import java.io.File;
import java.io.RandomAccessFile;
import java.security.InvalidKeyException;
import java.security.KeyStore;
import java.security.ProviderException;
import java.util.Arrays;

import android.security.keystore.KeyPermanentlyInvalidatedException;
import javax.crypto.AEADBadTagException;

// Run on a device by tools/android/secure_store_check.sh (app_process, the real AndroidKeyStore).
public final class SecureStoreCheck {
    static int fails = 0;

    static void check(boolean ok, String what) {
        System.out.println((ok ? "ok   " : "FAIL ") + what);
        if (!ok) fails++;
    }

    public static void main(String[] args) throws Exception {
        File root = new File(args[0]);
        String alias = "check-" + System.nanoTime();
        // app_process has no app's providers; install the keystore's as an app process would.
        Class.forName("android.security.keystore2.AndroidKeyStoreProvider")
                .getMethod("install").invoke(null);
        KeyStore ks = KeyStore.getInstance("AndroidKeyStore");
        ks.load(null);

        Exception transientErr = new InvalidKeyException("Keystore operation failed",
                new ProviderException("busy"));
        check(!ZiguiSecureStore.permanent(transientErr), "a keystore error is not permanent");
        check(!ZiguiSecureStore.permanent(new ProviderException()), "a provider error passes");
        check(ZiguiSecureStore.permanent(new AEADBadTagException()), "a bad tag is permanent");
        check(ZiguiSecureStore.permanent(new InvalidKeyException(
                new KeyPermanentlyInvalidatedException())), "an invalidated key is permanent");

        byte[] k1 = ZiguiSecureStore.getKey(root, alias);
        check(k1 != null && k1.length == 32, "first use makes a key");
        check(Arrays.equals(k1, ZiguiSecureStore.getKey(root, alias)), "the same key after");

        // A damaged blob is lost; reset keeps the entry that sealed it.
        File blob = new File(root, "zigui-secure/" + alias + ".seal");
        flip(blob);
        byte[] lost = ZiguiSecureStore.getKey(root, alias);
        check(lost != null && lost.length == 1, "a blob that won't open reads as lost");
        byte[] k2 = ZiguiSecureStore.resetKey(root, alias);
        check(k2 != null && !Arrays.equals(k1, k2), "reset makes a new key");
        check(ks.containsAlias(ZiguiSecureStore.sealAlias(alias, 0)), "the old entry stays");
        check(ks.containsAlias(ZiguiSecureStore.sealAlias(alias, 1)), "the new one is next");
        check(Arrays.equals(k2, ZiguiSecureStore.getKey(root, alias)), "the new key holds");

        // The set-aside blob, mended, opens again under its own generation.
        File[] aside = new File(root, "zigui-secure").listFiles(
                (d, n) -> n.startsWith(alias + ".seal.lost-") && !n.endsWith(".gen"));
        check(aside != null && aside.length == 1, "one blob set aside");
        File note = new File(aside[0].getPath() + ".gen");
        check(note.exists() && new String(java.nio.file.Files.readAllBytes(note.toPath()))
                .equals("0"), "with a note of its key's generation");
        flip(aside[0]);
        String other = alias + "-back";
        File dir = new File(root, "zigui-secure");
        check(aside[0].renameTo(new File(dir, other + ".seal")), "put back under a name");
        // Its key's alias is the generation-0 one of the first alias: open it the same way.
        ks.load(null);
        javax.crypto.SecretKey sk = ((KeyStore.SecretKeyEntry) ks.getEntry(
                ZiguiSecureStore.sealAlias(alias, 0), null)).getSecretKey();
        byte[] raw = java.nio.file.Files.readAllBytes(new File(dir, other + ".seal").toPath());
        int ivLen = raw[0] & 0xff;
        javax.crypto.Cipher c = javax.crypto.Cipher.getInstance("AES/GCM/NoPadding");
        c.init(javax.crypto.Cipher.DECRYPT_MODE, sk,
                new javax.crypto.spec.GCMParameterSpec(128, raw, 1, ivLen));
        check(Arrays.equals(k1, c.doFinal(raw, 1 + ivLen, raw.length - 1 - ivLen)),
                "the kept blob opens with its old key");

        ks.deleteEntry(ZiguiSecureStore.sealAlias(alias, 0));
        ks.deleteEntry(ZiguiSecureStore.sealAlias(alias, 1));
        System.out.println(fails == 0 ? "PASS" : "FAILED " + fails);
        System.exit(fails == 0 ? 0 : 1);
    }

    static void flip(File f) throws Exception {
        try (RandomAccessFile r = new RandomAccessFile(f, "rw")) {
            r.seek(r.length() - 1);
            int b = r.read();
            r.seek(r.length() - 1);
            r.write(b ^ 1);
        }
    }
}
