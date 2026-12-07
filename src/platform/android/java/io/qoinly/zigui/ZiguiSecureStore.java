package io.qoinly.zigui;

import android.content.Context;
import android.os.Build;
import android.security.keystore.KeyPermanentlyInvalidatedException;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.security.KeyStore;
import java.security.SecureRandom;

import javax.crypto.AEADBadTagException;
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

    // The 32-byte key, made on first use; {LOST} when a kept key can't be unsealed again; null
    // when the Keystore can't be used now (a busy or restarting keystore is never a lost key).
    public static byte[] getKey(Context ctx, String alias) {
        return getKey(ctx.getFilesDir(), alias);
    }

    static byte[] getKey(File filesDir, String alias) {
        try {
            File file = sealFile(filesDir, alias);
            String sealAlias = sealAlias(alias, readGen(file.getParentFile(), alias));
            if (!file.exists()) return create(getOrCreateSealKey(sealAlias), file);
            SecretKey seal = existingSealKey(sealAlias);
            if (seal == null) return new byte[] {LOST};
            byte[] blob = readAll(file);
            int ivLen = blob.length > 0 ? blob[0] & 0xff : 0;
            if (ivLen == 0 || 1 + ivLen >= blob.length) return new byte[] {LOST};
            try {
                return unseal(seal, blob);
            } catch (Exception e) {
                return permanent(e) ? new byte[] {LOST} : null;
            }
        } catch (Exception e) {
            return null;
        }
    }

    // Whether a failure to unseal will happen again on every try: the blob doesn't match its
    // key, or the key was invalidated. Anything else (a busy keystore, a system error) is
    // treated as passing, and on API 33+ a failure the keystore calls transient always is.
    static boolean permanent(Throwable e) {
        boolean found = false;
        for (Throwable c = e; c != null; c = c.getCause()) {
            if (Build.VERSION.SDK_INT >= 33 && c instanceof android.security.KeyStoreException
                    && ((android.security.KeyStoreException) c).isTransientFailure()) {
                return false;
            }
            if (c instanceof AEADBadTagException) found = true;
            if (c instanceof KeyPermanentlyInvalidatedException) found = true;
        }
        return found;
    }

    // Puts a fresh key in place of a lost one, only after the user agreed. The old blob is
    // renamed aside with a note of its key's generation, and its Keystore entry stays: the new
    // key is made under the next generation's alias, so the old blob still opens if it can.
    public static byte[] resetKey(Context ctx, String alias) {
        return resetKey(ctx.getFilesDir(), alias);
    }

    static byte[] resetKey(File filesDir, String alias) {
        try {
            File file = sealFile(filesDir, alias);
            File dir = file.getParentFile();
            dir.mkdirs();
            int gen = readGen(dir, alias);
            KeyStore ks = KeyStore.getInstance(KEYSTORE);
            ks.load(null);
            int next = gen + 1;
            while (ks.containsAlias(sealAlias(alias, next))) next++; // left by a reset cut short
            if (file.exists()) {
                File aside = freeAside(dir, alias);
                if (aside == null) return null;
                // The note first: a blob set aside without one would read as generation 0.
                File note = new File(dir, aside.getName() + GEN);
                writeAtomic(note, Integer.toString(gen).getBytes());
                if (!file.renameTo(aside)) {
                    note.delete();
                    return null;
                }
            }
            writeGen(dir, alias, next); // first: a blob is never sealed under an unrecorded alias
            return create(getOrCreateSealKey(sealAlias(alias, next)), file);
        } catch (Exception e) {
            return null;
        }
    }

    // The sealed blobs live in one folder an app can leave out of backups with one rule: a
    // blob restored without its Keystore key can't be opened. A blob an older build kept in the
    // files dir itself moves in.
    private static final String DIR = "zigui-secure";
    // Beside a blob: the generation of the Keystore alias that seals it (none: generation 0).
    private static final String GEN = ".gen";

    private static File sealFile(File filesDir, String alias) {
        File dir = new File(filesDir, DIR);
        File file = new File(dir, alias + ".seal");
        File legacy = new File(filesDir, alias + ".seal");
        if (!file.exists() && legacy.exists()) {
            dir.mkdirs();
            if (!legacy.renameTo(file)) return legacy;
        }
        return file;
    }

    static String sealAlias(String alias, int gen) {
        return gen == 0 ? "zigui-seal-" + alias : "zigui-seal-" + alias + "-" + gen;
    }

    private static int readGen(File dir, String alias) throws Exception {
        File f = new File(dir, alias + ".seal" + GEN);
        if (!f.exists()) return 0;
        int gen = Integer.parseInt(new String(readAll(f)).trim());
        if (gen < 0) throw new java.io.IOException("bad generation");
        return gen;
    }

    private static void writeGen(File dir, String alias, int gen) throws Exception {
        writeAtomic(new File(dir, alias + ".seal" + GEN), Integer.toString(gen).getBytes());
    }

    // Whole or not at all: written beside, then renamed in.
    private static void writeAtomic(File f, byte[] data) throws Exception {
        File tmp = new File(f.getParentFile(), f.getName() + ".tmp");
        writeAll(tmp, data);
        if (!tmp.renameTo(f)) throw new java.io.IOException("not written: " + f.getName());
    }

    // <alias>.seal.lost-<ms>, with a count after it when that name is taken: a rename never
    // lands on a blob set aside before.
    private static File freeAside(File dir, String alias) {
        String base = alias + ".seal.lost-" + System.currentTimeMillis();
        for (int i = 0; i < 1000; i++) {
            File f = new File(dir, i == 0 ? base : base + "-" + i);
            if (!f.exists() && !new File(dir, f.getName() + GEN).exists()) return f;
        }
        return null;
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
