package io.qoinly.zigui;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.content.pm.ProviderInfo;
import android.database.Cursor;
import android.database.MatrixCursor;
import android.net.Uri;
import android.os.ParcelFileDescriptor;
import android.provider.OpenableColumns;
import android.webkit.MimeTypeMap;
import java.io.File;
import java.io.FileNotFoundException;
import java.io.IOException;
import java.util.List;
import java.util.Locale;

// Serves the files a share (napi.links.share_file) writes to cacheDir/shared/<folder>/<name>,
// read-only, as content://<package>.zigui.share/<folder>/<name>. The manifest declares it
// not exported with grantUriPermissions, so only an app the share's intent granted can read,
// and only the one file. androidx's FileProvider does the same, but zigui takes no androidx.
public class ZiguiShareProvider extends ContentProvider {
    @Override
    public boolean onCreate() {
        return true;
    }

    // Declared exported or without grants, any app could read the share; refuse to start.
    @Override
    public void attachInfo(Context context, ProviderInfo info) {
        super.attachInfo(context, info);
        if (info.exported) {
            throw new SecurityException("ZiguiShareProvider must not be exported");
        }
        if (!info.grantUriPermissions) {
            throw new SecurityException("ZiguiShareProvider must grant URI permissions");
        }
    }

    // The file a URI names, or null for anything but <folder>/<name> under the share root.
    private File file(Uri uri) {
        List<String> parts = uri.getPathSegments();
        if (parts.size() != 2) {
            return null;
        }
        for (String part : parts) {
            if (part.isEmpty() || part.startsWith(".") || part.contains("/")) {
                return null;
            }
        }
        try {
            File root = new File(getContext().getCacheDir(), "shared").getCanonicalFile();
            File f = new File(new File(root, parts.get(0)), parts.get(1)).getCanonicalFile();
            File parent = f.getParentFile();
            if (parent == null || !root.equals(parent.getParentFile()) || !f.isFile()) {
                return null;
            }
            return f;
        } catch (IOException e) {
            return null;
        }
    }

    @Override
    public ParcelFileDescriptor openFile(Uri uri, String mode) throws FileNotFoundException {
        if (!"r".equals(mode)) {
            throw new FileNotFoundException("read only");
        }
        File f = file(uri);
        if (f == null) {
            throw new FileNotFoundException(uri.toString());
        }
        return ParcelFileDescriptor.open(f, ParcelFileDescriptor.MODE_READ_ONLY);
    }

    // The name and size a receiving app asks for to show the attachment.
    @Override
    public Cursor query(
            Uri uri, String[] projection, String selection, String[] args, String order) {
        File f = file(uri);
        if (f == null) {
            return null;
        }
        String[] columns = projection != null
                ? projection
                : new String[] { OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE };
        String[] names = new String[columns.length];
        Object[] values = new Object[columns.length];
        int n = 0;
        for (String column : columns) {
            if (OpenableColumns.DISPLAY_NAME.equals(column)) {
                names[n] = column;
                values[n] = f.getName();
                n++;
            } else if (OpenableColumns.SIZE.equals(column)) {
                names[n] = column;
                values[n] = f.length();
                n++;
            }
        }
        String[] keptNames = new String[n];
        Object[] keptValues = new Object[n];
        System.arraycopy(names, 0, keptNames, 0, n);
        System.arraycopy(values, 0, keptValues, 0, n);
        MatrixCursor cursor = new MatrixCursor(keptNames, 1);
        cursor.addRow(keptValues);
        return cursor;
    }

    @Override
    public String getType(Uri uri) {
        String name = uri.getLastPathSegment();
        int dot = name == null ? -1 : name.lastIndexOf('.');
        String type = dot < 0
                ? null
                : MimeTypeMap.getSingleton()
                        .getMimeTypeFromExtension(name.substring(dot + 1).toLowerCase(Locale.ROOT));
        return type != null ? type : "application/octet-stream";
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        throw new UnsupportedOperationException("read only");
    }

    @Override
    public int delete(Uri uri, String selection, String[] args) {
        throw new UnsupportedOperationException("read only");
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] args) {
        throw new UnsupportedOperationException("read only");
    }
}
