package io.qoinly.zigui;

import android.content.Context;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.security.KeyStore;
import java.security.SecureRandom;

import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

// A hardware-backed secret store: returns a stable 32-byte key for an alias, generated
// once and kept across launches. The raw key never sits in the clear on disk - it is
// sealed with an AES-GCM key held in the AndroidKeyStore (non-extractable, TEE-backed
// where present), and only the sealed blob lives in the app's files dir (zigui-secure/). The
// native side reads this through JNI; a failure returns null (secrets stay off), and a key that
// was kept but can't be unsealed again reads as lost rather than being quietly replaced.
public final class ZiguiSecureStore {
    private static final String KEYSTORE = "AndroidKeyStore";
    private static final String TRANSFORM = "AES/GCM/NoPadding";
    private static final int KEY_BYTES = 32;
    private static final int TAG_BITS = 128;

    // The one byte getKey returns when the kept key can not be read back: the sealed blob is
    // there, but its AndroidKeyStore key is gone (a restored backup, a cleared Keystore) or no
    // longer opens it. Nothing is regenerated then; only resetKey replaces it.
    private static final byte LOST = 1;

    public static byte[] getOrCreateKey(Context ctx, String alias) {
        byte[] k = getKey(ctx, alias);
        return k != null && k.length == KEY_BYTES ? k : null;
    }

    // The 32-byte key, made on first use; {LOST} when a kept key can't be unsealed; null when
    // the Keystore can't be used now.
    public static byte[] getKey(Context ctx, String alias) {
        String sealAlias = "zigui-seal-" + alias;
        try {
            File file = sealFile(ctx, alias);
            if (file.exists()) {
                SecretKey seal = existingSealKey(sealAlias);
                if (seal == null) return new byte[] {LOST};
                byte[] blob = readAll(file);
                if (blob.length < 2 || (blob[0] & 0xff) == 0 || 1 + (blob[0] & 0xff) >= blob.length) {
                    return new byte[] {LOST};
                }
                try {
                    return unseal(seal, blob);
                } catch (java.security.GeneralSecurityException e) {
                    // A bad tag or a permanently invalidated key: this blob won't open again.
                    return new byte[] {LOST};
                }
            }
            return create(getOrCreateSealKey(sealAlias), file);
        } catch (Exception e) {
            return null;
        }
    }

    // Puts a fresh key in place of a lost one. The old blob is renamed aside, not deleted, and
    // the Keystore entry that no longer opens it is replaced. Only after the user agreed.
    public static byte[] resetKey(Context ctx, String alias) {
        String sealAlias = "zigui-seal-" + alias;
        try {
            File file = sealFile(ctx, alias);
            if (file.exists()) {
                File aside = new File(file.getParentFile(),
                        alias + ".seal.lost-" + System.currentTimeMillis());
                if (!file.renameTo(aside)) return null;
            }
            KeyStore ks = KeyStore.getInstance(KEYSTORE);
            ks.load(null);
            if (ks.containsAlias(sealAlias)) ks.deleteEntry(sealAlias);
            return create(getOrCreateSealKey(sealAlias), file);
        } catch (Exception e) {
            return null;
        }
    }

    // The sealed blobs live in one folder an app can leave out of backups with one rule: a
    // blob restored without its Keystore key can't be opened. A blob an older build kept in the
    // files dir itself moves in.
    private static final String DIR = "zigui-secure";

    private static File sealFile(Context ctx, String alias) {
        File dir = new File(ctx.getFilesDir(), DIR);
        File file = new File(dir, alias + ".seal");
        File legacy = new File(ctx.getFilesDir(), alias + ".seal");
        if (!file.exists() && legacy.exists()) {
            dir.mkdirs();
            if (!legacy.renameTo(file)) return legacy;
        }
        return file;
    }

    private static byte[] create(SecretKey seal, File file) throws Exception {
        File dir = file.getParentFile();
        if (dir != null) dir.mkdirs();
        byte[] key = new byte[KEY_BYTES];
        new SecureRandom().nextBytes(key);
        writeAll(file, seal(seal, key));
        return key;
    }

    private static SecretKey existingSealKey(String alias) throws Exception {
        KeyStore ks = KeyStore.getInstance(KEYSTORE);
        ks.load(null);
        KeyStore.Entry entry;
        try {
            entry = ks.getEntry(alias, null);
        } catch (java.security.UnrecoverableEntryException e) {
            return null; // there, but it can't be used again
        }
        return entry instanceof KeyStore.SecretKeyEntry
                ? ((KeyStore.SecretKeyEntry) entry).getSecretKey()
                : null;
    }

    // The AndroidKeyStore AES key that seals the master key - created on first use and
    // reused thereafter, so the sealed blob stays decryptable across launches.
    private static SecretKey getOrCreateSealKey(String alias) throws Exception {
        KeyStore ks = KeyStore.getInstance(KEYSTORE);
        ks.load(null);
        KeyStore.Entry entry = ks.getEntry(alias, null);
        if (entry instanceof KeyStore.SecretKeyEntry) {
            return ((KeyStore.SecretKeyEntry) entry).getSecretKey();
        }
        KeyGenerator kg = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE);
        kg.init(new KeyGenParameterSpec.Builder(alias,
                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build());
        return kg.generateKey();
    }

    // [ivLen | iv | ciphertext+tag]. GCM picks a fresh random IV per seal.
    private static byte[] seal(SecretKey k, byte[] data) throws Exception {
        Cipher c = Cipher.getInstance(TRANSFORM);
        c.init(Cipher.ENCRYPT_MODE, k);
        byte[] iv = c.getIV();
        byte[] ct = c.doFinal(data);
        byte[] out = new byte[1 + iv.length + ct.length];
        out[0] = (byte) iv.length;
        System.arraycopy(iv, 0, out, 1, iv.length);
        System.arraycopy(ct, 0, out, 1 + iv.length, ct.length);
        return out;
    }

    private static byte[] unseal(SecretKey k, byte[] blob) throws Exception {
        int ivLen = blob[0] & 0xff;
        Cipher c = Cipher.getInstance(TRANSFORM);
        c.init(Cipher.DECRYPT_MODE, k, new GCMParameterSpec(TAG_BITS, blob, 1, ivLen));
        return c.doFinal(blob, 1 + ivLen, blob.length - 1 - ivLen);
    }

    private static byte[] readAll(File f) throws Exception {
        byte[] buf = new byte[(int) f.length()];
        try (FileInputStream in = new FileInputStream(f)) {
            int off = 0;
            while (off < buf.length) {
                int n = in.read(buf, off, buf.length - off);
                if (n < 0) break;
                off += n;
            }
        }
        return buf;
    }

    private static void writeAll(File f, byte[] data) throws Exception {
        try (FileOutputStream out = new FileOutputStream(f)) {
            out.write(data);
        }
    }

    private ZiguiSecureStore() {}
}
