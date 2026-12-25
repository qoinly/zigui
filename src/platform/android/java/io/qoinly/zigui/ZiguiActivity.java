package io.qoinly.zigui;

import android.app.NativeActivity;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.content.Context;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ActivityInfo;
import android.content.pm.PackageManager;
import android.database.Cursor;
import java.lang.reflect.Method;
import java.util.List;
import java.util.function.Consumer;
import android.hardware.biometrics.BiometricPrompt;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.CancellationSignal;
import android.provider.DocumentsContract;
import android.provider.OpenableColumns;
import android.provider.Settings;
import android.telephony.SmsManager;
import android.text.Editable;
import android.text.InputFilter;
import android.text.InputType;
import android.text.Spanned;
import android.text.TextWatcher;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowInsets;
import android.view.WindowInsetsAnimation;
import android.view.WindowInsetsController;
import android.view.KeyEvent;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputMethodManager;
import android.widget.EditText;
import android.widget.TextView;
import android.window.BackEvent;
import android.window.OnBackAnimationCallback;
import android.window.OnBackInvokedCallback;
import android.window.OnBackInvokedDispatcher;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.Arrays;

// zigui's shipped activity shell. A thin shim over NativeActivity: the superclass
// still loads the native library and runs the exported ANativeActivity_onCreate, so
// all rendering and touch stay native. This subclass exists only for the things a
// pure NativeActivity lacks - a hidden EditText that owns the IME, the back funnel,
// the document-picker result, the BiometricPrompt, and the accessibility delegators.
// Every framework callback is mirrored to native; the shell forwards, never decides.
// It is package-agnostic (loads whichever .so the manifest's android.app.lib_name
// names), so any app can declare it in its manifest and write zero Java.
public class ZiguiActivity extends NativeActivity {
    private EditText edit;
    private int plainInputType;
    private int imeAction = EditorInfo.IME_ACTION_DONE;
    // The app draws the field; the editor is a 1x1 stand-in. In landscape the keyboard would
    // otherwise cover the screen with its own copy of the editor.
    private static final int IN_PLACE =
        EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_FLAG_NO_FULLSCREEN;
    // The focused field holds a secret, masked or revealed (see applySecure).
    private boolean secretField;
    // Delta mode (a multi-line editor has focus): the editor holds only FILLER, each edit is
    // reported as deletions before the caret plus inserted text, then the filler is put back.
    private static final String FILLER = "                ";
    private boolean delta;
    private boolean refilling;
    private int editDeleted;
    private String editInserted = "";
    private boolean changing; // inside a text change, which reports its own caret
    private boolean placing; // the shell itself placing the caret, which it reports itself
    private boolean editing; // a field holds the keyboard (setEditing)
    private int reported = -1; // the caret last reported to native
    private Object layoutComponent; // androidx.window.extensions.layout.WindowLayoutComponent
    private Consumer<Object> layoutConsumer;
    private Method addLayoutListener;
    private Method removeLayoutListener;

    @Override
    protected void onCreate(Bundle state) {
        loadAppLibrary();
        super.onCreate(state);
        deleteSharedFolders(new File(getCacheDir(), "shared"), SHARED_KEEP_MS);
        applySecureScreen();
        setupFoldListener();
        setupImeInsetListener();
        // The keyboard only ever opens because a field asked for it. Without this the system can
        // bring it back with the window (seen after the app restarts while it was up), over a
        // screen with no field focused, where nothing would hide it again.
        int adjust = getWindow().getAttributes().softInputMode & WindowManager.LayoutParams.SOFT_INPUT_MASK_ADJUST;
        getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_HIDDEN | adjust);
        edit = new EditText(this) {
            // A cursor moved with no edit (arrow keys, the keyboard's cursor control, a screen
            // reader by character or word) reaches no TextWatcher; the kit draws its caret from
            // what is reported.
            @Override
            protected void onSelectionChanged(int start, int end) {
                super.onSelectionChanged(start, end);
                if (delta || refilling || changing || placing || !hasFocus()) return;
                if (start == reported) return; // the caret an edit just reported
                report(getText().toString(), start);
            }

            // With no field being edited the keyboard gets no connection to this editor, so it
            // can't take a hardware key, come up for it and type into the last field's text.
            @Override
            public InputConnection onCreateInputConnection(EditorInfo info) {
                return editing ? super.onCreateInputConnection(info) : null;
            }
        };
        edit.setFilters(new InputFilter[] { fieldBytes });
        // Focusable only while a field holds the keyboard (setEditing). As the window's only
        // focusable view it would otherwise take focus with no field focused, and a key from a
        // hardware keyboard would land in it and bring the soft keyboard up over no field.
        setEditing(false);
        // 1x1 so it never visibly paints over the native surface, but still has a
        // real size + a place in the hierarchy so it can take focus and raise the IME.
        addContentView(edit, new ViewGroup.LayoutParams(1, 1));
        // A field holds one line, so the keyboard's Return is an action, not a line break.
        // It is reported to the kit, which leaves what it does to the app, as on iOS.
        edit.setInputType(InputType.TYPE_CLASS_TEXT);
        edit.setImeOptions(EditorInfo.IME_ACTION_DONE | IN_PLACE);
        plainInputType = edit.getInputType();
        // One hidden editor serves every field, so a filled-in password would be offered to
        // whichever field comes next; autofill stays off.
        if (Build.VERSION.SDK_INT >= 26) {
            edit.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        }
        // A hardware Tab goes to the app as a field key, as on the desktops, instead of moving
        // the window's focus (only this editor is focusable) or typing a tab.
        edit.setOnKeyListener(new View.OnKeyListener() {
            public boolean onKey(View v, int code, KeyEvent ev) {
                if (code != KeyEvent.KEYCODE_TAB || delta) return false;
                if (ev.getAction() == KeyEvent.ACTION_DOWN) nativeOnTab(ev.isShiftPressed());
                return true;
            }
        });
        edit.setOnEditorActionListener(new TextView.OnEditorActionListener() {
            public boolean onEditorAction(TextView v, int action, KeyEvent ev) {
                if (delta) return false;
                // A hardware Enter arrives twice, down and up; report it once.
                if (ev != null && ev.getAction() != KeyEvent.ACTION_DOWN) return true;
                nativeOnReturn();
                return true; // keep the keyboard up
            }
        });
        edit.addTextChangedListener(new TextWatcher() {
            public void beforeTextChanged(CharSequence s, int a, int b, int c) {
                changing = true;
            }
            public void onTextChanged(CharSequence s, int start, int before, int count) {
                if (!delta || refilling) return;
                editDeleted += before;
                editInserted += s.subSequence(start, start + count).toString();
            }
            public void afterTextChanged(Editable s) {
                changing = false;
                if (!delta) {
                    if (refilling) return; // the editor clearing a secret, not the user typing
                    report(s.toString(), edit.getSelectionStart());
                    return;
                }
                if (refilling) return;
                int deleted = editDeleted;
                String inserted = editInserted;
                editDeleted = 0;
                editInserted = "";
                if (deleted > 0 || inserted.length() > 0) nativeOnDelta(deleted, inserted);
                // Refill only after a real change: every rewrite is reported to the IME, and
                // rewriting on its own echoes would loop.
                if (FILLER.contentEquals(s)) return;
                refilling = true;
                s.replace(0, s.length(), FILLER);
                edit.setSelection(FILLER.length());
                refilling = false;
            }
        });
        // Predictive back (the default at targetSdk 36 on Android 16) retires
        // onBackPressed: the legacy key no longer reaches the Activity, so back must
        // come from the OnBackInvokedDispatcher instead. The callback is registered only while
        // back has something to do in the app (a pushed page, an open sheet: native says so
        // through setBackEnabled); at the root it is not, so the system plays its own
        // back-to-home animation. From API 34 it is an OnBackAnimationCallback, whose progress
        // drives the app's predictive back; a back key or button still arrives as a plain
        // onBackInvoked. When the soft keyboard is up it owns a higher-priority callback and
        // hides first. onBackPressed below still covers API < 33.
        if (Build.VERSION.SDK_INT >= 34) {
            backCallback = new OnBackAnimationCallback() {
                public void onBackStarted(BackEvent e) {
                    nativeOnBackGesture(0, e.getTouchX(), e.getTouchY(), e.getProgress(),
                        e.getSwipeEdge());
                }
                public void onBackProgressed(BackEvent e) {
                    nativeOnBackGesture(1, e.getTouchX(), e.getTouchY(), e.getProgress(),
                        e.getSwipeEdge());
                }
                public void onBackCancelled() {
                    nativeOnBackGesture(2, 0, 0, 0, 0);
                }
                public void onBackInvoked() {
                    if (!nativeOnBack()) {
                        moveTaskToBack(true);
                    }
                }
            };
        } else if (Build.VERSION.SDK_INT >= 33) {
            backCallback = new OnBackInvokedCallback() {
                public void onBackInvoked() {
                    if (!nativeOnBack()) {
                        moveTaskToBack(true);
                    }
                }
            };
        }
    }

    // The back callback, made once (null below API 33), and whether it is registered now.
    private OnBackInvokedCallback backCallback;
    private boolean backRegistered;

    // Native: whether back has something to do in the app. Called only when that changes.
    public void setBackEnabled(final boolean on) {
        runOnUiThread(new Runnable() {
            public void run() {
                if (backCallback == null || on == backRegistered) return;
                OnBackInvokedDispatcher d = getOnBackInvokedDispatcher();
                if (on) {
                    d.registerOnBackInvokedCallback(
                        OnBackInvokedDispatcher.PRIORITY_DEFAULT, backCallback);
                } else {
                    d.unregisterOnBackInvokedCallback(backCallback);
                }
                backRegistered = on;
            }
        });
    }

    // The JNI native methods below resolve only against libraries the ClassLoader
    // loaded; NativeActivity's own dlopen does not register with it. So load the same
    // .so the manifest's android.app.lib_name names - read from this activity's
    // meta-data rather than hardcoded, so the shell works for any app's library.
    private void loadAppLibrary() {
        try {
            ActivityInfo ai = getPackageManager().getActivityInfo(
                getComponentName(), PackageManager.GET_META_DATA);
            String lib = ai.metaData != null
                ? ai.metaData.getString("android.app.lib_name") : null;
            if (lib != null) {
                System.loadLibrary(lib);
            }
        } catch (PackageManager.NameNotFoundException e) {
            // leave it to NativeActivity; the JNI natives may then be unresolved
        }
    }

    // Called from native on the first frame when screen reader support is built in: the view
    // that hands accessibility services the semantics tree. By name, as the class is packaged
    // only with that support. The hidden editor is no screen reader stop of its own, but stands in
    // for the field it edits (see ZiguiA11y.field).
    public Object a11yHost() {
        try {
            Class<?> c = Class.forName("io.qoinly.zigui.ZiguiA11y", true, getClassLoader());
            Object host = c.getConstructor(ZiguiActivity.class).newInstance(this);
            edit.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
            // The theme's action bar sits under the native surface, never seen: never read.
            int bar = getResources().getIdentifier("action_bar_container", "id", "android");
            View barView = bar != 0 ? getWindow().getDecorView().findViewById(bar) : null;
            if (barView != null) {
                barView.setImportantForAccessibility(
                    View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS);
            }
            return host;
        } catch (ReflectiveOperationException e) {
            return null;
        }
    }

    // Called from native when a text field gains focus: seed the editor with the
    // field's current value and raise the keyboard.
    public void showKeyboard(
        final String initial, final boolean password, final boolean masked, final int kind
    ) {
        runOnUiThread(new Runnable() {
            public void run() {
                placing = true;
                setDelta(false);
                plainInputType = inputTypeFor(kind);
                imeAction = kind == KIND_URL
                    ? EditorInfo.IME_ACTION_GO
                    : EditorInfo.IME_ACTION_DONE;
                // The previous field's secret goes while the editor is still a password: a
                // plain session started over it would hand it to the keyboard.
                forgetSecret();
                // The type before the text: a password value never sits in a plain session.
                secretField = password;
                applySecure(masked);
                edit.setText(initial);
                edit.setSelection(initial.length());
                // setText reported the caret at the start; the kit draws it where typing goes.
                // The kit counts bytes and clamps to the text, so past the end lands at the end.
                report(initial, Integer.MAX_VALUE);
                placing = false;
                setEditing(true);
                edit.requestFocus();
                attachImeRide();
                InputMethodManager imm =
                    (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
                imm.showSoftInput(edit, 0);
            }
        });
    }

    // Called from native when a completion is accepted: replace a range of the field's text
    // (UTF-16 indexes) and put the caret after it. The keyboard's session restarts, or the
    // word it was composing would come back over the replacement.
    public void replaceText(
        final int start, final int end, final String text
    ) {
        runOnUiThread(new Runnable() {
            public void run() {
                if (delta) return;
                Editable e = edit.getText();
                int a = Math.max(0, Math.min(start, e.length()));
                int b = Math.max(a, Math.min(end, e.length()));
                placing = true;
                e.replace(a, b, text);
                edit.setSelection(a + text.length());
                placing = false;
                report(e.toString(), a + text.length());
                InputMethodManager imm =
                    (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
                imm.restartInput(edit);
            }
        });
    }

    // Called from native when a multi-line editor gains focus. Its text stays native; the
    // keyboard only feeds edits. No suggestions or autocorrect: they would rewrite text the
    // editor cannot see, and an editor holds code more often than prose.
    public void showKeyboardDelta() {
        runOnUiThread(new Runnable() {
            public void run() {
                forgetSecret();
                setDelta(true);
                refilling = true;
                edit.setText(FILLER);
                edit.setSelection(FILLER.length());
                refilling = false;
                setEditing(true);
                edit.requestFocus();
                attachImeRide();
                InputMethodManager imm =
                    (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
                imm.showSoftInput(edit, 0);
            }
        });
    }

    // Called from native when a focused field's secret is hidden or revealed.
    public void setSecureField(final boolean password, final boolean masked) {
        runOnUiThread(new Runnable() {
            public void run() {
                if (delta) return;
                if (secretField && !password) forgetSecret(); // no longer a secret: drop it first
                secretField = password;
                placing = true;
                applySecure(masked);
                placing = false;
            }
        });
    }

    // A secret field tells the keyboard it holds a password: no suggestions and nothing
    // learned (personalized learning off too), masked or, revealed, a visible password. The
    // options go first: setInputType restarts the keyboard's session with whatever it has.
    private void applySecure(boolean masked) {
        int want = !secretField
            ? plainInputType
            : masked
                ? InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD
                : InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD;
        int options = imeAction | IN_PLACE
            | (secretField ? EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING : 0);
        if (edit.getInputType() == want && edit.getImeOptions() == options) return;
        int end = edit.getSelectionEnd();
        edit.setImeOptions(options);
        edit.setInputType(want);
        // A new input type puts the caret at the start; keep it where typing goes.
        if (end < 0) end = edit.length();
        edit.setSelection(end);
        report(edit.getText().toString(), end);
    }

    // What a field holds decides what the keyboard offers. Text gets suggestions; a URL the
    // URI layout and none; code (keys, values, variable names) none and nothing corrected:
    // suggestions there only rewrite what the user meant. The kinds match zigui's Keyboard.
    private static final int KIND_URL = 1;
    private static final int KIND_PLAIN = 2;

    private static int inputTypeFor(int kind) {
        if (kind == KIND_URL) {
            return InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_URI
                | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS;
        }
        if (kind == KIND_PLAIN) {
            return InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
                | InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD;
        }
        return InputType.TYPE_CLASS_TEXT;
    }

    // Clear a secret out of the editor while it is still a password, unreported: the field
    // it belonged to has its value already, and no less secure session may ever see it.
    private void forgetSecret() {
        if (!secretField) return;
        refilling = true;
        edit.getText().clear();
        refilling = false;
        secretField = false;
    }

    private void setDelta(boolean on) {
        if (delta == on) return;
        delta = on;
        editDeleted = 0;
        editInserted = "";
        edit.setImeOptions(EditorInfo.IME_ACTION_DONE | IN_PLACE);
        // setInputType re-sets the text it holds; that is no edit to report as a delta.
        refilling = true;
        edit.setInputType(on
            ? InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE
                | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
                | InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
            : plainInputType);
        refilling = false;
    }

    // A one-line field holds at most FIELD_BYTES of UTF-8 (src/field_size.zig). The editor takes
    // no more than that, so what it holds and what the field shows stay the same text; an edit
    // that would go past it keeps as much of the new text as fits, whole characters only. A
    // multi-line editor keeps its text native and feeds edits only, so it has no cap here.
    private static final int FIELD_BYTES = 4096;

    private final InputFilter fieldBytes = new InputFilter() {
        public CharSequence filter(
            CharSequence src, int start, int end, Spanned dest, int dstart, int dend
        ) {
            if (delta) return null;
            int kept = utf8Bytes(dest, 0, dstart) + utf8Bytes(dest, dend, dest.length());
            int room = FIELD_BYTES - kept;
            if (utf8Bytes(src, start, end) <= room) return null;
            int i = start;
            int used = 0;
            while (i < end) {
                int cp = Character.codePointAt(src, i);
                int units = Character.charCount(cp);
                int n = utf8Bytes(cp);
                if (i + units > end || used + n > room) break;
                used += n;
                i += units;
            }
            return src.subSequence(start, i);
        }
    };

    private static int utf8Bytes(int cp) {
        if (cp < 0x80) return 1;
        if (cp < 0x800) return 2;
        return cp < 0x10000 ? 3 : 4;
    }

    private static int utf8Bytes(CharSequence s, int start, int end) {
        int n = 0;
        int i = start;
        while (i < end) {
            int cp = Character.codePointAt(s, i);
            n += utf8Bytes(cp);
            i += Character.charCount(cp);
        }
        return n;
    }

    private void report(String text, int caret) {
        reported = caret;
        nativeOnText(text, caret);
    }

    // The hidden editor, for ZiguiA11y: it stands in the tree for the field it edits.
    EditText editor() {
        return edit;
    }

    // Whether the window is kept out of screenshots, recordings, casts and the recent apps
    // picture (napi.device.secure_screen). Static, so an activity made again in this process
    // (a configuration change the manifest does not take) gives its window the same before it
    // draws; a new process starts with it off. Volatile: set from a native thread, read on the
    // UI thread in onCreate with nothing else ordering the two.
    private static volatile boolean secureScreen;

    public void setSecureScreen(final boolean on) {
        secureScreen = on;
        runOnUiThread(new Runnable() {
            public void run() {
                applySecureScreen();
            }
        });
    }

    private void applySecureScreen() {
        int flag = WindowManager.LayoutParams.FLAG_SECURE;
        getWindow().setFlags(secureScreen ? flag : 0, flag);
    }

    // Dark status and navigation bar icons over a light app, light icons over a dark one.
    public void setLightSystemBars(final boolean light) {
        runOnUiThread(new Runnable() {
            public void run() {
                if (Build.VERSION.SDK_INT >= 30) {
                    WindowInsetsController c = getWindow().getInsetsController();
                    if (c == null) return;
                    int mask = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS
                        | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
                    c.setSystemBarsAppearance(light ? mask : 0, mask);
                    return;
                }
                View decor = getWindow().getDecorView();
                int bits = View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
                int flags = decor.getSystemUiVisibility();
                decor.setSystemUiVisibility(light ? (flags | bits) : (flags & ~bits));
            }
        });
    }

    public void hideKeyboard() {
        runOnUiThread(new Runnable() {
            public void run() {
                detachImeRide();
                InputMethodManager imm =
                    (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
                imm.hideSoftInputFromWindow(edit.getWindowToken(), 0);
                setEditing(false);
                forgetSecret(); // no password sits in the editor once its field is done
            }
        });
    }

    // Whether a field is being edited: only then can the hidden editor hold focus and give the
    // keyboard a connection. Each change restarts the keyboard's input. Ending drops the old
    // connection, even when the editor has already lost its focus (a hardware Escape takes it).
    // Starting gives the keyboard a real one again: without the restart it would keep the empty
    // session from the end, still type through key events, but no longer know the field's kind
    // (a password among them).
    private void setEditing(boolean on) {
        boolean was = editing;
        editing = on;
        InputMethodManager imm =
            (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
        if (was && !on) {
            imm.restartInput(edit);
            edit.clearFocus();
        }
        edit.setFocusable(on);
        edit.setFocusableInTouchMode(on);
        if (!was && on) {
            edit.requestFocus();
            imm.restartInput(edit);
        }
    }

    // The legacy back path, below Android 16 where the OnBackInvokedDispatcher above
    // is not used without the manifest opt-in. native pops the route stack; an
    // unconsumed press falls through to the default (background the app). The native
    // input queue leaves Back unhandled on purpose, so this and the callback above are
    // the only ways a press reaches the route stack, once each.
    @Override
    public void onBackPressed() {
        if (!nativeOnBack()) {
            super.onBackPressed();
        }
    }

    // The document picker (native open_file -> startActivityForResult) returns here.
    // Matches the picker's FILE_REQUEST_CODE; the chosen content URI is not a path the
    // native side can open, so import a private copy into cacheDir and hand native the
    // display name + that copy's absolute path. A dismiss or failure cancels the pick.
    private static final int FILE_REQUEST_CODE = 0x5A16;
    private static final int SAVE_REQUEST_CODE = 0x5A17;
    // A save's outcome as nativeOnSave reports it: zigui's SaveOutcome values.
    private static final int SAVE_SAVED = 0;
    private static final int SAVE_CANCELLED = 1;
    private static final int SAVE_FAILED = 2;
    private String pendingSavePath;
    // A save from memory: held only until the picker returns, then zeroed. Lost (and the
    // save failed) if the process dies meanwhile, rather than kept anywhere on disk.
    private byte[] pendingSaveBytes;

    @Override
    protected void onActivityResult(int req, int res, Intent data) {
        super.onActivityResult(req, res, data);
        if (req == SHARE_REQUEST_CODE) {
            shareReported = true;
            shareReportedPicked = sharePicked || res == RESULT_OK;
            nativeOnShare(shareReportedPicked ? SHARE_SHARED : SHARE_CANCELLED);
            return;
        }
        if (req == SAVE_REQUEST_CODE) {
            String src = pendingSavePath;
            byte[] bytes = pendingSaveBytes;
            pendingSavePath = null;
            pendingSaveBytes = null;
            Uri target = (res == RESULT_OK && data != null) ? data.getData() : null;
            int outcome;
            // A dismissed picker is the user's choice, not a failure: the app shows nothing.
            if (target == null) {
                outcome = SAVE_CANCELLED;
            } else if (bytes == null && src == null) {
                // Restarted while the picker was up: what was to be saved is gone, so drop the
                // empty document the picker made.
                deleteQuietly(target);
                outcome = SAVE_FAILED;
            } else if (bytes != null) {
                outcome = writeBytesToUri(bytes, target) ? SAVE_SAVED : SAVE_FAILED;
            } else {
                outcome = (src != null && copyFileToUri(src, target)) ? SAVE_SAVED : SAVE_FAILED;
            }
            if (bytes != null) {
                Arrays.fill(bytes, (byte) 0);
            }
            nativeOnSave(outcome);
            return;
        }
        if (req != FILE_REQUEST_CODE) {
            return;
        }
        Uri uri = (res == RESULT_OK && data != null) ? data.getData() : null;
        if (uri == null) {
            nativeOnFileCancel();
            return;
        }
        String name = displayName(uri);
        String path = importToCache(uri, name);
        if (path == null) {
            nativeOnFileCancel();
            return;
        }
        nativeOnFile(name, path);
    }

    // The content URI's human display name (OpenableColumns.DISPLAY_NAME), or "file"
    // when the provider does not supply one.
    private String displayName(Uri uri) {
        String name = "file";
        try (Cursor c = getContentResolver().query(uri, null, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                int i = c.getColumnIndex(OpenableColumns.DISPLAY_NAME);
                if (i >= 0) {
                    String v = c.getString(i);
                    if (v != null && !v.isEmpty()) {
                        name = v;
                    }
                }
            }
        } catch (Exception e) {
            // keep the fallback name
        }
        return name;
    }

    // native save_file calls here: stash the source file and launch the system
    // create-document picker seeded with the suggested name. onActivityResult copies the
    // file to the chosen location. Runs on the UI thread (the JNI call already is).
    public void startSaveDocument(String name, String srcPath) {
        if (pendingSaveBytes != null) {
            Arrays.fill(pendingSaveBytes, (byte) 0);
            pendingSaveBytes = null;
        }
        pendingSavePath = srcPath;
        Intent i = new Intent(Intent.ACTION_CREATE_DOCUMENT);
        i.addCategory(Intent.CATEGORY_OPENABLE);
        i.setType("application/octet-stream");
        i.putExtra(Intent.EXTRA_TITLE, name);
        try {
            startActivityForResult(i, SAVE_REQUEST_CODE);
        } catch (Exception e) {
            pendingSavePath = null;
            nativeOnSave(SAVE_FAILED);
        }
    }

    // native save_bytes calls here: hold the bytes and launch the create-document picker
    // seeded with the suggested name and type. onActivityResult writes them to the chosen
    // location and zeroes them. Runs on the UI thread (the JNI call already is).
    public void startSaveBytes(String name, String mime, byte[] bytes) {
        if (pendingSaveBytes != null) {
            Arrays.fill(pendingSaveBytes, (byte) 0);
        }
        pendingSaveBytes = bytes;
        pendingSavePath = null;
        Intent i = new Intent(Intent.ACTION_CREATE_DOCUMENT);
        i.addCategory(Intent.CATEGORY_OPENABLE);
        i.setType(mime.isEmpty() ? "application/octet-stream" : mime);
        i.putExtra(Intent.EXTRA_TITLE, name);
        try {
            startActivityForResult(i, SAVE_REQUEST_CODE);
        } catch (Exception e) {
            pendingSaveBytes = null;
            Arrays.fill(bytes, (byte) 0);
            nativeOnSave(SAVE_FAILED);
        }
    }

    // A file share (native share_file). The folder stays until the next share: the receiving
    // app may read the file after the chooser is gone.
    private static final int SHARE_REQUEST_CODE = 0x5A18;
    // A share's outcome as nativeOnShare reports it: zigui's ShareOutcome values.
    private static final int SHARE_SHARED = 0;
    private static final int SHARE_CANCELLED = 1;
    private static final int SHARE_FAILED = 2;
    private int shareSequence;
    private boolean sharePicked;
    private boolean shareReported;
    private boolean shareReportedPicked;
    private BroadcastReceiver sharePickReceiver;
    // The chooser reports a pick through a broadcast; the nonce tells ours from a forged one.
    private long shareNonce;

    public void startShareBytes(String name, String mime, byte[] bytes) {
        try {
            shareBytes(name, mime, bytes);
        } catch (Exception e) {
            deleteSharedFolders(new File(getCacheDir(), "shared"));
            nativeOnShare(SHARE_FAILED);
        }
    }

    private void shareBytes(String name, String mime, byte[] bytes) {
        String authority = getPackageName() + ".zigui.share";
        if (getPackageManager().resolveContentProvider(authority, 0) == null) {
            nativeOnShare(SHARE_FAILED); // the manifest declares no ZiguiShareProvider
            return;
        }
        File root = new File(getCacheDir(), "shared");
        deleteSharedFolders(root);
        shareSequence++;
        String folder = (System.currentTimeMillis() / 1000) + "-" + shareSequence;
        File dir = new File(root, folder);
        if (!dir.mkdirs() || !writeFile(new File(dir, name), bytes)) {
            deleteSharedFolders(root);
            nativeOnShare(SHARE_FAILED);
            return;
        }
        Uri uri = new Uri.Builder().scheme("content").authority(authority)
                .appendPath(folder).appendPath(name).build();
        Intent send = new Intent(Intent.ACTION_SEND);
        send.setType(mime);
        send.putExtra(Intent.EXTRA_STREAM, uri);
        send.setClipData(ClipData.newRawUri(name, uri));
        send.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        String action = getPackageName() + ".zigui.SHARE_PICKED";
        listenForSharePick(action);
        shareNonce = new java.security.SecureRandom().nextLong();
        Intent picked = new Intent(action).setPackage(getPackageName());
        picked.putExtra("zigui.nonce", shareNonce);
        int mutable = Build.VERSION.SDK_INT >= 31 ? PendingIntent.FLAG_MUTABLE : 0;
        int flags = PendingIntent.FLAG_UPDATE_CURRENT | mutable;
        PendingIntent pick = PendingIntent.getBroadcast(this, SHARE_REQUEST_CODE, picked, flags);
        Intent chooser = Intent.createChooser(send, null, pick.getIntentSender());
        chooser.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        startActivityForResult(chooser, SHARE_REQUEST_CODE);
    }

    // The pick can land after the chooser's result: a dismissed share is then reported shared.
    private void listenForSharePick(String action) {
        sharePicked = false;
        shareReported = false;
        shareReportedPicked = false;
        if (sharePickReceiver != null) {
            return;
        }
        sharePickReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (intent.getLongExtra("zigui.nonce", 0) != shareNonce || shareNonce == 0) {
                    return;
                }
                sharePicked = true;
                if (shareReported && !shareReportedPicked) {
                    shareReportedPicked = true;
                    nativeOnShare(SHARE_SHARED);
                }
            }
        };
        IntentFilter filter = new IntentFilter(action);
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(sharePickReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(sharePickReceiver, filter);
        }
    }

    private boolean writeFile(File out, byte[] bytes) {
        try (FileOutputStream os = new FileOutputStream(out)) {
            os.write(bytes);
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    // At start only folders older than this go: a receiving app may still read a newer one.
    private static final long SHARED_KEEP_MS = 10 * 60 * 1000;

    private static void deleteSharedFolders(File root) {
        deleteSharedFolders(root, 0);
    }

    // root/<folder>/<file>: two levels, as startShareBytes makes them.
    private static void deleteSharedFolders(File root, long keepMs) {
        File[] folders = root.listFiles();
        if (folders == null) {
            return;
        }
        long cutoff = System.currentTimeMillis() - keepMs;
        for (File folder : folders) {
            if (keepMs > 0 && folder.lastModified() > cutoff) {
                continue;
            }
            File[] files = folder.listFiles();
            if (files != null) {
                for (File f : files) {
                    f.delete();
                }
            }
            folder.delete();
        }
    }

    // Write the held bytes straight to the chosen content URI; true on success. A failed
    // write deletes the document the picker created, so no empty or partial file is left.
    private boolean writeBytesToUri(byte[] bytes, Uri uri) {
        try (OutputStream os = getContentResolver().openOutputStream(uri, "w")) {
            if (os != null) {
                os.write(bytes);
                return true;
            }
        } catch (Exception e) {
            // fall through to the cleanup
        }
        deleteQuietly(uri);
        return false;
    }

    private void deleteQuietly(Uri uri) {
        try {
            DocumentsContract.deleteDocument(getContentResolver(), uri);
        } catch (Exception e) {
            // the provider keeps it; nothing more to do
        }
    }

    // Copy the app's temp export file to the chosen content URI; true on success.
    private boolean copyFileToUri(String srcPath, Uri uri) {
        try (InputStream is = new FileInputStream(srcPath);
             OutputStream os = getContentResolver().openOutputStream(uri)) {
            if (os == null) {
                return false;
            }
            byte[] tmp = new byte[8192];
            int n;
            while ((n = is.read(tmp)) != -1) {
                os.write(tmp, 0, n);
            }
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    // Copy the picked content into a readable cacheDir file; returns its absolute path,
    // or null on failure. The leaf keeps the user's file name (callers derive names from
    // the basename, e.g. a multipart filename), so uniqueness comes from a per-pick
    // directory instead of a prefix. The name may carry separators, so it is sanitized.
    private String importToCache(Uri uri, String name) {
        File root = new File(getCacheDir(), "picked");
        // Per-pick folders a caller emptied (it deleted its copy) go; one holding a file stays,
        // since an app may keep that path (an upload in a saved request).
        File[] old = root.listFiles();
        if (old != null) {
            int left = 4096; // the same bound as iOS; the rest wait for a later pick
            for (File d : old) {
                if (left-- == 0) break;
                String[] inside = d.list();
                if (d.isDirectory() && inside != null && inside.length == 0) d.delete();
            }
        }
        File dir = new File(root, String.valueOf(System.nanoTime()));
        if (!dir.mkdirs()) {
            return null;
        }
        File out = new File(dir, name.replaceAll("[^A-Za-z0-9._-]", "_"));
        try (InputStream is = getContentResolver().openInputStream(uri);
             FileOutputStream os = new FileOutputStream(out)) {
            if (is == null) {
                return null;
            }
            byte[] tmp = new byte[8192];
            int n;
            while ((n = is.read(tmp)) != -1) {
                os.write(tmp, 0, n);
            }
        } catch (Exception e) {
            return null;
        }
        return out.getAbsolutePath();
    }

    // native authenticate() calls here: build and show a BiometricPrompt on the UI
    // thread, then bridge only the two terminal outcomes (succeeded / error, which
    // covers a user cancel and a lockout) back to native as 1 / 2. A transient
    // onAuthenticationFailed (a non-matching finger) leaves the prompt up, so it is
    // not bridged. BiometricPrompt is API 28+; older devices report a failure.
    public void authenticateBiometric(final String title, final String subtitle) {
        if (Build.VERSION.SDK_INT < 28) {
            nativeOnBiometric(2);
            return;
        }
        runOnUiThread(new Runnable() {
            public void run() {
                BiometricPrompt prompt = new BiometricPrompt.Builder(ZiguiActivity.this)
                    .setTitle(title)
                    .setSubtitle(subtitle)
                    .setNegativeButton("Cancel", getMainExecutor(),
                        new DialogInterface.OnClickListener() {
                            public void onClick(DialogInterface dialog, int which) {}
                        })
                    .build();
                prompt.authenticate(new CancellationSignal(), getMainExecutor(),
                    new BiometricPrompt.AuthenticationCallback() {
                        @Override
                        public void onAuthenticationSucceeded(
                                BiometricPrompt.AuthenticationResult result) {
                            nativeOnBiometric(1);
                        }
                        @Override
                        public void onAuthenticationError(int code, CharSequence msg) {
                            nativeOnBiometric(2);
                        }
                    });
            }
        });
    }

    // The optional accessibility + notification-listener services are reached by
    // native through their own static methods (FindClass on the service), so the
    // shell carries no reference to them - an app bundles a service only if it uses it.

    // Broadcast subscription: one context-registered receiver, its filter growing as
    // native subscribes actions. onReceive runs on the main thread (no Handler given),
    // so the native forward is on the same thread the kit polls from.
    private final BroadcastReceiver bcReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context ctx, Intent intent) {
            nativeOnBroadcast(intent.getAction(), ZiguiBroadcast.decode(intent));
        }
    };
    private IntentFilter bcFilter;
    private boolean bcRegistered;

    public void broadcastSubscribe(final String action) {
        runOnUiThread(new Runnable() {
            public void run() {
                if (bcFilter == null) {
                    bcFilter = new IntentFilter();
                }
                bcFilter.addAction(action);
                if (bcRegistered) {
                    unregisterReceiver(bcReceiver);
                }
                // RECEIVER_EXPORTED, not NOT_EXPORTED: some system broadcasts come
                // from a process other than system_server (SMS_RECEIVED is sent by
                // the phone process), and NOT_EXPORTED drops those. Protected system
                // broadcasts cannot be forged by other apps, so this is safe; an app
                // subscribing to a custom (non-protected) action should know other
                // apps could then trigger it.
                if (Build.VERSION.SDK_INT >= 33) {
                    registerReceiver(bcReceiver, bcFilter, Context.RECEIVER_EXPORTED);
                } else {
                    registerReceiver(bcReceiver, bcFilter);
                }
                bcRegistered = true;
            }
        });
    }

    // native sms.read() calls here: query the inbox for the most recent messages as
    // "address\tbody" lines (Cursor handling is far simpler in Java than over JNI).
    // An ungranted READ_SMS makes query throw SecurityException; that, and any other
    // failure, comes back as an empty string.
    private static final int SMS_MAX_ROWS = 20;

    public String smsRead() {
        Cursor cur;
        try {
            cur = getContentResolver().query(
                Uri.parse("content://sms/inbox"),
                new String[] {"address", "body"},
                null, null, "date DESC");
        } catch (SecurityException e) {
            return ""; // READ_SMS not granted
        }
        if (cur == null) {
            return "";
        }
        StringBuilder sb = new StringBuilder();
        try {
            int rows = 0;
            while (rows < SMS_MAX_ROWS && cur.moveToNext()) {
                sb.append(cur.getString(0)).append('\t')
                  .append(cur.getString(1)).append('\n');
                rows++;
            }
        } catch (Exception e) {
            return "";
        } finally {
            cur.close();
        }
        return sb.toString();
    }

    // native sms.send() calls here: hand the message to SmsManager, dividing a long
    // body into multipart parts. An ungranted SEND_SMS (or any send failure) is
    // swallowed - the native side treats send as fire-and-forget.
    public void smsSend(String address, String body) {
        SmsManager sms = Build.VERSION.SDK_INT >= 31
            ? getSystemService(SmsManager.class)
            : SmsManager.getDefault();
        if (sms == null) {
            return;
        }
        try {
            ArrayList<String> parts = sms.divideMessage(body);
            if (parts.size() > 1) {
                sms.sendMultipartTextMessage(address, null, parts, null, null);
            } else {
                sms.sendTextMessage(address, null, body, null, null);
            }
        } catch (Exception e) {
            // SEND_SMS not granted, or the send failed
        }
    }

    // Permissions. Native bridges these; the PackageManager / SharedPreferences chains
    // are far terser in Java than in JNI (the same reason the sms helpers live here).
    private static final String PERM_ASKED_PREFS = "zigui_permissions_asked";

    // The manifest's runtime permissions, "\n"-joined, so a screen drives off the
    // manifest instead of hardcoding names. Empty when none are declared.
    public String permissionsDeclared() {
        try {
            String[] ps = getPackageManager()
                .getPackageInfo(getPackageName(), PackageManager.GET_PERMISSIONS)
                .requestedPermissions;
            if (ps == null) {
                return "";
            }
            StringBuilder sb = new StringBuilder();
            for (String p : ps) {
                if (sb.length() > 0) {
                    sb.append('\n');
                }
                sb.append(p);
            }
            return sb.toString();
        } catch (Exception e) {
            return "";
        }
    }

    // 0 granted, 1 not-requested, 2 declined (askable), 3 declined permanently. The OS
    // reports never-asked and "don't ask again" the same way (rationale false), so an
    // asked flag persisted on request() splits the two.
    public int permissionState(String name) {
        if (checkSelfPermission(name) == PackageManager.PERMISSION_GRANTED) {
            return 0;
        }
        if (shouldShowRequestPermissionRationale(name)) {
            return 2;
        }
        boolean asked = getSharedPreferences(PERM_ASKED_PREFS, MODE_PRIVATE)
            .getBoolean(name, false);
        return asked ? 3 : 1;
    }

    // Marks the attempt (so permissionState can later tell permanent-deny from
    // never-asked) and raises the system dialog.
    public void permissionRequest(String name) {
        getSharedPreferences(PERM_ASKED_PREFS, MODE_PRIVATE)
            .edit().putBoolean(name, true).apply();
        requestPermissions(new String[] { name }, 0);
    }

    // Fold posture from the OEM window-layout extension (androidx.window.extensions), the
    // same source androidx.window reads - present on foldables and the foldable emulator,
    // reached by reflection so no library is bundled. Each WindowLayoutInfo carries the
    // FoldingFeature with its state; forward the state to native. Absent on non-foldables,
    // where native stays flat. The listener is bound only while the activity is resumed.
    private void setupFoldListener() {
        try {
            Class<?> provider = Class.forName("androidx.window.extensions.WindowExtensionsProvider");
            Object ext = provider.getMethod("getWindowExtensions").invoke(null);
            layoutComponent = ext.getClass().getMethod("getWindowLayoutComponent").invoke(ext);
            if (layoutComponent == null) {
                return;
            }
            addLayoutListener = layoutComponent.getClass().getMethod(
                "addWindowLayoutInfoListener", android.app.Activity.class, Consumer.class);
            removeLayoutListener = layoutComponent.getClass().getMethod(
                "removeWindowLayoutInfoListener", Consumer.class);
            final Class<?> folding = Class.forName("androidx.window.extensions.layout.FoldingFeature");
            layoutConsumer = new Consumer<Object>() {
                public void accept(Object info) {
                    int state = 0; // no folding feature = flat
                    try {
                        List<?> feats = (List<?>) info.getClass()
                            .getMethod("getDisplayFeatures").invoke(info);
                        for (Object f : feats) {
                            if (folding.isInstance(f)) {
                                state = (Integer) folding.getMethod("getState").invoke(f);
                            }
                        }
                    } catch (Throwable t) {
                        // leave state at flat
                    }
                    nativeOnFold(state);
                }
            };
        } catch (Throwable t) {
            layoutComponent = null; // extension unavailable: not a foldable
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (layoutComponent != null && addLayoutListener != null && layoutConsumer != null) {
            try {
                addLayoutListener.invoke(layoutComponent, this, layoutConsumer);
            } catch (Throwable t) {}
        }
    }

    @Override
    protected void onPause() {
        super.onPause();
        stopImeAnimation();
        if (layoutComponent != null && removeLayoutListener != null && layoutConsumer != null) {
            try {
                removeLayoutListener.invoke(layoutComponent, layoutConsumer);
            } catch (Throwable t) {}
        }
    }

    // Forward the soft-keyboard (IME) bottom inset to native whenever window insets change,
    // so a scroll can keep the focused field above the keyboard. API 30+ (the ime() type);
    // older devices never report it. The default inset handling is preserved.
    private void setupImeInsetListener() {
        if (Build.VERSION.SDK_INT < 30) {
            return;
        }
        getWindow().getDecorView().setOnApplyWindowInsetsListener(
            new View.OnApplyWindowInsetsListener() {
                public WindowInsets onApplyWindowInsets(View v, WindowInsets insets) {
                    try {
                        // Mid-animation these are already the end state; the frames come from
                        // onProgress, so passing this one on would jump the layout there.
                        if (!imeAnimating) {
                            nativeOnImeInset(insets.getInsets(WindowInsets.Type.ime()).bottom);
                        }
                        // The bars too: a window made again while they were hidden (coming back
                        // from a full-screen app) reads none, and they come back with no other
                        // callback, so the top bar would stay under the status bar.
                        android.graphics.Insets bars =
                            insets.getInsets(WindowInsets.Type.systemBars());
                        nativeOnBarInsets(bars.left, bars.top, bars.right, bars.bottom);
                        noteImeVisible(insets.isVisible(WindowInsets.Type.ime()));
                        if (!insets.isVisible(WindowInsets.Type.ime())) attachImeRide();
                    } catch (Throwable t) {}
                    return v.onApplyWindowInsets(insets);
                }
            });
        getWindow().getDecorView().setWindowInsetsAnimationCallback(imeAnimation());
    }

    // The keyboard's own open and close animation, frame by frame, so what rides on it moves
    // with it rather than jumping to where it ends.
    private boolean imeAnimating;

    // Built here, after the API 30 check, so an older device never loads the class.
    private WindowInsetsAnimation.Callback imeAnimation() {
        int mode = WindowInsetsAnimation.Callback.DISPATCH_MODE_CONTINUE_ON_SUBTREE;
        return new WindowInsetsAnimation.Callback(mode) {
            // Called before the end-state insets are applied, so the listener skips them.
            @Override
            public void onPrepare(WindowInsetsAnimation a) {
                if ((a.getTypeMask() & WindowInsets.Type.ime()) != 0) imeAnimating = true;
            }

            @Override
            public WindowInsetsAnimation.Bounds onStart(WindowInsetsAnimation a,
                    WindowInsetsAnimation.Bounds bounds) {
                // A pause between onPrepare and here already ended it: do not start it again.
                if ((a.getTypeMask() & WindowInsets.Type.ime()) == 0) return bounds;
                if (!imeAnimating) return bounds;
                try {
                    nativeOnImeMoving(true);
                } catch (Throwable t) {}
                return bounds;
            }

            @Override
            public WindowInsets onProgress(WindowInsets insets,
                    List<WindowInsetsAnimation> running) {
                if (!imeAnimating) return insets;
                try {
                    nativeOnImeInset(insets.getInsets(WindowInsets.Type.ime()).bottom);
                } catch (Throwable t) {}
                return insets;
            }

            @Override
            public void onEnd(WindowInsetsAnimation a) {
                if ((a.getTypeMask() & WindowInsets.Type.ime()) == 0) return;
                imeAnimating = false;
                try {
                    WindowInsets now = getWindow().getDecorView().getRootWindowInsets();
                    if (now != null) {
                        nativeOnImeInset(now.getInsets(WindowInsets.Type.ime()).bottom);
                    }
                    nativeOnImeMoving(false);
                } catch (Throwable t) {}
            }
        };
    }

    // An animation cut off by a pause or teardown never reaches onEnd; left set, the native
    // side would keep drawing every frame until the next keyboard animation.
    private void stopImeAnimation() {
        if (!imeAnimating) return;
        imeAnimating = false;
        try {
            nativeOnImeMoving(false);
        } catch (Throwable t) {}
    }

    // A hide the app asks for runs without the ride. With the callback set, the keyboard's
    // animation steps on the UI thread, which a heavy frame (an alert's blurred backdrop on a
    // slow GPU) can hold for seconds, and the keyboard stays up that long. Without it the
    // system animates on its own thread; what rides on the keyboard jumps down at the end.
    // The ride comes back once the keyboard is gone, or when the next field opens it.
    private boolean imeRideOff;

    private void detachImeRide() {
        if (Build.VERSION.SDK_INT < 30 || imeRideOff) return;
        WindowInsets now = getWindow().getDecorView().getRootWindowInsets();
        if (now == null || !now.isVisible(WindowInsets.Type.ime())) return;
        stopImeAnimation();
        getWindow().getDecorView().setWindowInsetsAnimationCallback(null);
        imeRideOff = true;
    }

    private void attachImeRide() {
        if (Build.VERSION.SDK_INT < 30 || !imeRideOff) return;
        getWindow().getDecorView().setWindowInsetsAnimationCallback(imeAnimation());
        imeRideOff = false;
    }

    private native void nativeOnImeMoving(boolean moving);

    private native void nativeOnImeInset(int px);

    // The system bars' insets in pixels, each time the window's insets change.
    private native void nativeOnBarInsets(int left, int top, int right, int bottom);

    // The keyboard went away and stayed away: the user put it down (Back, the hide key). A
    // moment's grace first, as a field switch restarts the keyboard's session and can hide it
    // in passing; a floating or hardware keyboard never shows as an inset, so never trips it.
    private boolean imeVisible;

    private void noteImeVisible(boolean visible) {
        boolean was = imeVisible;
        imeVisible = visible;
        if (visible || !was || delta) return;
        edit.removeCallbacks(imeDismissCheck); // one check pending at a time
        edit.postDelayed(imeDismissCheck, 200);
    }

    private final Runnable imeDismissCheck = new Runnable() {
        public void run() {
            if (imeVisible || delta) return;
            nativeOnImeDismissed();
        }
    };

    // A check still pending when the activity goes would call into a torn-down native side.
    @Override
    protected void onDestroy() {
        if (edit != null) edit.removeCallbacks(imeDismissCheck);
        stopImeAnimation(); // before super, while the native side is still there
        if (sharePickReceiver != null) {
            unregisterReceiver(sharePickReceiver);
            sharePickReceiver = null;
        }
        super.onDestroy();
    }

    private native void nativeOnImeDismissed();

    private native void nativeOnFold(int state);

    private native void nativeOnText(String text, int caret);

    private native void nativeOnDelta(int deleted, String inserted);

    private native void nativeOnReturn();

    private native void nativeOnTab(boolean shift);

    private native boolean nativeOnBack();

    // A predictive back gesture: phase 0 started, 1 progressed, 2 cancelled; touch in pixels,
    // progress 0 to 1, the swipe edge (BackEvent.EDGE_LEFT 0, EDGE_RIGHT 1).
    private native void nativeOnBackGesture(int phase, float x, float y, float progress, int edge);

    private native void nativeOnFile(String name, String path);

    private native void nativeOnFileCancel();

    private native void nativeOnSave(int outcome);

    private native void nativeOnShare(int outcome);

    private native void nativeOnBiometric(int result);

    private native void nativeOnBroadcast(String action, String[] kv);

    // Remove animations, or the animator duration scale at 0: zigui.reduce_motion() reads it.
    public boolean reduceMotion() {
        float scale = Settings.Global.getFloat(
                getContentResolver(), Settings.Global.ANIMATOR_DURATION_SCALE, 1f);
        return scale == 0f;
    }
}
