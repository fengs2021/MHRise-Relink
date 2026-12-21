package io.github.iamwilmar.mhriseport;

import android.content.Context;
import android.content.SharedPreferences;

import java.util.Arrays;

// Los ajustes de los controles, guardados en las preferencias de la app ("controles"): los táctiles (si se ven, su
// opacidad y tamaño, la vibración, deslizar de un botón a otro, la zona muerta de sus sticks), dónde está cada control,
// los combos (un botón en pantalla, o uno del mando, que pulsa varios de la consola) y el mando físico (zona muerta,
// gatillos, dónde lee el stick derecho). TouchPad dibuja y lee los táctiles; lo del mando lo aplica el loader
// (GameActivity.nativePad).
final class Controls {
    // Bits de nn::hid::NpadButton, como en runtime/src/loader/android_main.cpp.
    static final long A = 1L, B = 1L << 1, X = 1L << 2, Y = 1L << 3, LSTICK = 1L << 4, RSTICK = 1L << 5, L = 1L << 6,
            R = 1L << 7, ZL = 1L << 8, ZR = 1L << 9, PLUS = 1L << 10, MINUS = 1L << 11, LEFT = 1L << 12, UP = 1L << 13,
            RIGHT = 1L << 14, DOWN = 1L << 15;
    // The sticks' directions (NpadButton has them too): in a combo or a mapped key one pushes its stick all the way
    // that way (the loader's force_sticks), over the finger's and the controller's
    static final long LS_LEFT = 1L << 16, LS_UP = 1L << 17, LS_RIGHT = 1L << 18, LS_DOWN = 1L << 19, RS_LEFT = 1L << 20,
            RS_UP = 1L << 21, RS_RIGHT = 1L << 22, RS_DOWN = 1L << 23;

    // Los botones que se pueden poner en un combo, en el orden del menú, y su nombre.
    static final long[] BUTTONS = {A, B, X, Y, L, R, ZL, ZR, PLUS, MINUS, LSTICK, RSTICK, UP, DOWN, LEFT, RIGHT,
            LS_UP, LS_DOWN, LS_LEFT, LS_RIGHT, RS_UP, RS_DOWN, RS_LEFT, RS_RIGHT};
    static final String[] NAMES = {"A", "B", "X", "Y", "L", "R", "ZL", "ZR", "+", "−", "L3", "R3", "↑", "↓", "←", "→",
            "LS↑", "LS↓", "LS←", "LS→", "RS↑", "RS↓", "RS←", "RS→"};

    static String names(long mask) {
        StringBuilder s = new StringBuilder();
        for (int i = 0; i < BUTTONS.length; i++) {
            if ((mask & BUTTONS[i]) == 0) continue;
            if (s.length() > 0) s.append('+');
            s.append(NAMES[i]);
        }
        return s.toString();
    }

    // Los controles en pantalla. Cada uno: dónde está su centro (fracción del ancho y del alto de la pantalla), su tamaño
    // (1: el suyo) y si se ve.
    enum Ctl {
        LSTICK, RSTICK, DPAD, A, B, X, Y, L, R, ZL, ZR, MINUS, PLUS, L3, R3, MENU, MOD, AUTO_ZR,
        DPAD_TOGGLE, HUD_MAP, HUD_ITEMS, COMBO1, COMBO2, COMBO3, COMBO4,
        COMBO5, COMBO6, COMBO7, COMBO8, HUD_WIREBUG, HUD_SCROLL, HUD_RADIAL, HUD_SHORTCUT,
        WIREBUG_A, WIREBUG_X, WIREBUG_B, PALAMUTE, AUTO_RUN_R, HUD_AMMO, WIREBUG_XA;

        boolean combo() { return ordinal() >= COMBO1.ordinal() && ordinal() <= COMBO8.ordinal(); }
        boolean wirebug() { return this == WIREBUG_A || this == WIREBUG_X || this == WIREBUG_B || this == WIREBUG_XA; }
        int comboIndex() { return ordinal() - COMBO1.ordinal(); }
        boolean hud() { return this == HUD_MAP || this == HUD_ITEMS || this == HUD_WIREBUG || this == HUD_SCROLL
                || this == HUD_RADIAL || this == HUD_SHORTCUT || this == HUD_AMMO; }
    }

    // La disposición tradicional: la de un mando, con todo a la vista. Sticks arriba a la izquierda y abajo a la derecha
    // (como la consola), la cruceta debajo del izquierdo, los cuatro botones arriba a la derecha, los gatillos en las
    // esquinas de arriba, − y + arriba en el centro con el menú entre ellos, y L3 / R3 al lado de su stick.
    static final float[][] HOME = {
        {0.12f, 0.46f, 1}, // LSTICK
        {0.73f, 0.78f, 1}, // RSTICK
        {0.26f, 0.79f, 1}, // DPAD
        {0.935f, 0.46f, 1}, // A
        {0.875f, 0.60f, 1}, // B
        {0.875f, 0.32f, 1}, // X
        {0.815f, 0.46f, 1}, // Y
        {0.16f, 0.10f, 1}, // L
        {0.84f, 0.10f, 1}, // R
        {0.05f, 0.21f, 1}, // ZL
        {0.95f, 0.21f, 1}, // ZR
        {0.42f, 0.07f, 1}, // MINUS
        {0.58f, 0.07f, 1}, // PLUS
        {0.045f, 0.70f, 1}, // L3
        {0.585f, 0.90f, 1}, // R3
        {0.50f, 0.07f, 1}, // MENU
        {0.34f, 0.07f, 1}, // MOD (the MOD UI: only there with Lua scripts installed)
        {0.20f, 0.25f, 0.8f}, // AUTO_ZR
        {0.32f, 0.60f, 0.7f}, // DPAD_TOGGLE
        {RiseMapLayout.HOME_X, RiseMapLayout.HOME_Y, 1}, // HUD_MAP (editor handle)
        {RiseItemBarLayout.HOME_X, RiseItemBarLayout.HOME_Y, 1}, // HUD_ITEMS (editor handle)
        {0.69f, 0.36f, 1}, // COMBO1
        {0.69f, 0.56f, 1}, // COMBO2
        {0.62f, 0.36f, 1}, // COMBO3
        {0.62f, 0.56f, 1}, // COMBO4
        {0.55f, 0.36f, 1}, // COMBO5
        {0.55f, 0.56f, 1}, // COMBO6
        {0.48f, 0.36f, 1}, // COMBO7
        {0.48f, 0.56f, 1}, // COMBO8
        {RiseWirebugLayout.HOME_X, RiseWirebugLayout.HOME_Y, 1}, // HUD_WIREBUG
        {RiseWeaponScrollLayout.HOME_X, RiseWeaponScrollLayout.HOME_Y, 1}, // HUD_SCROLL
        {RiseRadialLayout.HOME_X, RiseRadialLayout.HOME_Y, 1}, // HUD_RADIAL
        {RiseShortcutLayout.HOME_X, RiseShortcutLayout.HOME_Y, 1}, // HUD_SHORTCUT
        {0.8964f, 0.4571f, 1}, // WIREBUG_A
        {0.8887f, 0.3139f, 1}, // WIREBUG_X
        {0.8887f, 0.6000f, 1}, // WIREBUG_B
        {0.36f, 0.50f, 0.8f}, // PALAMUTE
        {0.045f, 0.50f, 0.8f}, // AUTO_RUN_R
        {RiseHudEditor.homeX(Ctl.HUD_AMMO), RiseHudEditor.homeY(Ctl.HUD_AMMO), 1}, // HUD_AMMO (optional)
        {0.76f, 0.60f, 1}, // WIREBUG_XA (optional)
    };

    // Combos are also the layout editor's added buttons (Add, or Copy as a new button): every button on the screen
    // that isn't one of the console's is a combo, so a controller button can always fire it too.
    static final int COMBOS = 8;
    // Keep all stored slots when the optional action-bar module is removed.
    static final int ACTION_BARS = 21, WHEELS = 3, WHEEL_BUTTONS = 4;

    // A button's look in the layout editor: its shape (0 its own) and an icon instead of its letters (0 none)
    static final String[] SHAPES = {"Its own", "Circle", "Rounded square", "Square"};
    // Plate colours a button can have instead of the game's wine (0), and their fills
    static final String[] COLORS = {"Wine (the game's)", "Black", "Crimson", "Navy", "Forest", "Purple", "Slate", "Clear"};
    static final int[] COLOR_FILLS = {0, 0xFF101010, 0xFF8A1420, 0xFF14285A, 0xFF1E4A22, 0xFF4A1E5A, 0xFF3C4650, 0x01000000};  // (clear: no plate, the edge only)
    static final String[] ICONS = {"None (letters)", "Arrow up", "Arrow down", "Arrow left", "Arrow right", "Star",
            "Diamond", "Shield", "Blade", "Crosshair", "Dash"};
    // Los botones del mando que pueden disparar un combo, en el orden en que el menú los recorre (0: ninguno).
    static final long[] PAD_TRIGGERS = {0, LSTICK, RSTICK, LSTICK | RSTICK, MINUS, PLUS, MINUS | PLUS, L | R, ZL | ZR, L | ZL,
                                        R | ZR, MINUS | L, MINUS | R, PLUS | L, PLUS | R};

    // Los toques
    boolean touchOn = true;     // los controles en pantalla (apagados: solo el botón del menú)
    int opacity = 70;           // %
    int size = 100;             // %
    int vibration = 2;          // 0 apagada, 1 suave, 2 media, 3 fuerte
    boolean slide = true;       // un dedo que pasa de un botón a otro suelta el primero y pulsa el segundo
    int wireLead = 70;
    int sprintDistance = 170, cancelRadius = 24;
    boolean runLock = true;
    int touchDeadzone = 8;      // % del radio del stick táctil
    boolean stickPress = true;  // un toque corto en un stick es L3 / R3
    boolean cameraSwipe = true; // dragging on the game (away from the controls) turns the camera
    boolean buttonCameraSwipe = true;
    int swipeSpeed = 100;       // %: how far the camera turns for a drag
    boolean autoZr = false;
    boolean floatingLeftStick = false;
    boolean androidBackOpensSettings = false;
    boolean hideOnPad = true;
    final float[][] place = new float[Ctl.values().length][3];
    final boolean[] shown = new boolean[Ctl.values().length];
    final int[] shape = new int[Ctl.values().length];  // SHAPES
    final int[] icon = new int[Ctl.values().length];   // ICONS
    final boolean[] hold = new boolean[Ctl.values().length];  // tap to hold: a tap presses it, the next tap lets go
    final int[] alpha = new int[Ctl.values().length];   // % of the overall opacity (100: as the others)
    final int[] color = new int[Ctl.values().length];   // COLORS
    final String[] label = new String[Ctl.values().length];  // its own text instead of its letters (null: none)
    final boolean[] image = new boolean[Ctl.values().length];  // a picture of the player's (imageFile) instead of the drawing
    final int[] outline = new int[Ctl.values().length];  // the edge's width, % of its usual (0: none)
    final boolean[] fit = new boolean[Ctl.values().length];  // the picture in its own shape (and touched there), not cut to the button's
    private final java.io.File images;  // where those pictures are kept (the app's own files: they stay)
    int imageVersion;  // goes up when a picture changes (TouchPad loads them again)
    boolean grid = false;  // the layout editor's grid: shown, and what's dragged snaps to it
    // Los combos
    final long[] combo = new long[COMBOS];     // los botones que pulsa (0: ninguno, y no sale en pantalla)
    int activeActionBar;
    final String[] actionBarName = new String[ACTION_BARS];
    final String[] actionBarLayout = new String[ACTION_BARS];
    final long[][] actionBarCombo = new long[ACTION_BARS][COMBOS];
    final boolean[] wheelEnabled = new boolean[WHEELS];
    final int[][] wheelCombo = {{1, 2, 3, 4}, {1, 2, 3, 4}, {1, 2, 3, 4}};
    // Button mapping: the controller key (an Android keycode) that presses each of BUTTONS instead of its own
    // (0: the usual one). Analog triggers count as L2 / R2 and a hat as the d-pad keys (android_main.cpp).
    final int[] mapKey = new int[BUTTONS.length];
    final long[] comboPad = new long[COMBOS];  // el botón (o los dos) del mando que lo dispara (0: ninguno)
    // A controller or keyboard key of any kind that fires it too (an Android keycode; 0: none), as the button mapping
    final int[] comboKey = new int[COMBOS];
    // El mando físico
    int padDeadzone = 12;   // % del recorrido del stick
    int trigger = 35;       // % del recorrido de un gatillo analógico desde el que cuenta como ZL / ZR
    int rightAxes = 0;      // 0 según el mando, 1 Z/RZ, 2 RX/RY (android_main.cpp: kAxes*)

    private final SharedPreferences prefs;
    private final RiseOptionalModules optional;

    RiseOptionalModules optional() { return optional == null ? RiseOptionalModules.EMPTY : optional; }

    static int actionBarCount() {
        return clampInt(RiseOptionalModules.ACTION_BARS.actionBarCount(), 14, ACTION_BARS);
    }

    static String cleanActionBarName(String value) {
        if (value == null) return null;
        value = value.trim();
        StringBuilder out = new StringBuilder();
        for (int offset = 0; offset < value.length();) {
            int point = value.codePointAt(offset);
            offset += Character.charCount(point);
            if (Character.isISOControl(point) || point == 0x2028 || point == 0x2029
                    || (point >= 0xd800 && point <= 0xdfff)) continue;
            if (out.length() + Character.charCount(point) > 24) break;
            out.appendCodePoint(point);
        }
        String name = out.toString().trim();
        return name.isEmpty() ? null : name;
    }

    Controls(Context context) {
        prefs = context.getSharedPreferences("controles", Context.MODE_PRIVATE);
        images = new java.io.File(context.getFilesDir(), "touch_images");
        resetLayout();
        load();
        optional = new RiseOptionalModules(prefs, context);
        // Seed the calibrated controls only on a fresh install. Preserve custom layouts on upgrades.
        if (!prefs.contains("disposicion")) {
            try (java.io.BufferedReader reader = new java.io.BufferedReader(new java.io.InputStreamReader(
                    context.getAssets().open("layout1219.json"), java.nio.charset.StandardCharsets.UTF_8))) {
                StringBuilder json = new StringBuilder();
                for (String line; (line = reader.readLine()) != null;) json.append(line);
                fromJson(new org.json.JSONObject(json.toString()));
                save();
            } catch (java.io.IOException | org.json.JSONException ex) {
                android.util.Log.w("Touch", "Cannot load bundled controls", ex);
            }
        }
    }

    // Everything shows except the right stick: camera swipe turns the camera instead (Show / hide brings it back)
    static boolean shownByDefault(Ctl c) { return c != Ctl.RSTICK; }

    void resetLayout() {
        for (Ctl c : Ctl.values()) {
            place[c.ordinal()] = HOME[c.ordinal()].clone();
            shown[c.ordinal()] = shownByDefault(c);
            shape[c.ordinal()] = icon[c.ordinal()] = color[c.ordinal()] = 0;
            hold[c.ordinal()] = false;
            alpha[c.ordinal()] = 100;
            outline[c.ordinal()] = 100;
            fit[c.ordinal()] = false;
            label[c.ordinal()] = null;  // (pictures stay: Remove takes one away)
        }
    }

    void resetControl(Ctl c) {
        int k = c.ordinal();
        place[k] = HOME[k].clone();
        shown[k] = shownByDefault(c);
        shape[k] = icon[k] = color[k] = 0;
        hold[k] = false;
        alpha[k] = outline[k] = 100;
        fit[k] = false;
        label[k] = null;
    }

    String comboName(int i) {
        String name = label[Ctl.COMBO1.ordinal() + i];
        return name == null ? "Combo " + (i + 1) : name;
    }

    static String cleanComboLabel(String value) {
        if (value == null) return null;
        String name = value.trim();
        if (name.length() > 24) name = name.substring(0, 24);
        return name.isEmpty() ? null : name;
    }

    // A control's name in the menus (combos by comboName)
    String name(Ctl c) { return c.combo() ? comboName(c.comboIndex()) : label(c); }

    // A control's name in the menus
    static String label(Ctl c) {
        switch (c) {
            case LSTICK: return "Left stick";
            case RSTICK: return "Right stick";
            case DPAD: return "D-pad";
            case MENU: return "Menu";
            case MOD: return "MOD UI";
            case AUTO_ZR: return "Auto ZR";
            case DPAD_TOGGLE: return "D-pad ±";
            case PALAMUTE: return "Ride / 骑狗";
            case AUTO_RUN_R: return "Auto run / 自动跑";
            case HUD_MAP: return "Map / 地图";
            case HUD_ITEMS: return "Items / 道具袋";
            case HUD_WIREBUG: return "Wirebug / 翔虫";
            case HUD_SCROLL: return "Weapon scroll / 技书";
            case HUD_RADIAL: return "Radial / 轮盘";
            case HUD_SHORTCUT: return "Shortcut / 快捷栏";
            case HUD_AMMO: return "Ammo / 子弹袋";
            case WIREBUG_A: return "Wirebug A / 翔虫 A";
            case WIREBUG_X: return "Wirebug X / 翔虫 X";
            case WIREBUG_B: return "Wirebug B / 翔虫 B";
            case WIREBUG_XA: return "Wirebug X+A / 翔虫 X+A";
            case MINUS: return "−";
            case PLUS: return "+";
            default:
                return c.name();
        }
    }

    private void load() {
        int layoutVersion = prefs.getInt("layout_version", 1);
        touchOn = prefs.getBoolean("tactil", touchOn);
        opacity = prefs.getInt("opacidad", opacity);
        size = prefs.getInt("tamano", size);
        vibration = prefs.getInt("vibracion", vibration);
        slide = prefs.getBoolean("deslizar", slide);
        wireLead = clampInt(prefs.getInt("wireLead",70),0,180);
        sprintDistance = clampInt(prefs.getInt("sprintDistance",170),110,240);
        cancelRadius = clampInt(prefs.getInt("cancelRadius",24),15,40);
        runLock = prefs.getBoolean("runLock",true);
        touchDeadzone = prefs.getInt("zona_tactil", touchDeadzone);
        stickPress = prefs.getBoolean("toque_stick", stickPress);
        cameraSwipe = prefs.getBoolean("camera_swipe", cameraSwipe);
        buttonCameraSwipe = prefs.getBoolean("button_camera_swipe", buttonCameraSwipe);
        swipeSpeed = clampInt(prefs.getInt("swipe_speed", swipeSpeed), 25, 500);
        autoZr = prefs.getBoolean("auto_zr", autoZr);
        floatingLeftStick = prefs.getBoolean("floating_left_stick", floatingLeftStick);
        androidBackOpensSettings = prefs.getBoolean("android_back_settings", androidBackOpensSettings);
        hideOnPad = prefs.getBoolean("hide_on_pad", hideOnPad);
        padDeadzone = prefs.getInt("zona_mando", padDeadzone);
        trigger = prefs.getInt("gatillo", trigger);
        rightAxes = prefs.getInt("stick_derecho", rightAxes);
        for (int i = 0; i < BUTTONS.length; i++) mapKey[i] = prefs.getInt("map_key" + i, 0);
        for (int i = 0; i < COMBOS; i++) {
            combo[i] = prefs.getLong("combo" + i, 0);
            comboPad[i] = prefs.getLong("combo_mando" + i, 0);
            comboKey[i] = prefs.getInt("combo_key" + i, 0);
        }
        grid = prefs.getBoolean("grid", grid);
        // "LSTICK:0.12,0.46,1,1,0,0,0;..." (x, y, tamaño, se ve, forma, icono, tap to hold): lo que no esté, como viene
        for (String item : prefs.getString("disposicion", "").split(";")) {
            String[] kv = item.split(":");
            if (kv.length != 2) continue;
            try {
                Ctl c = Ctl.valueOf(kv[0].equals("HUD_QUEST") ? "HUD_SCROLL" : kv[0]);
                String[] v = kv[1].split(",");
                place[c.ordinal()][0] = Float.parseFloat(v[0]);
                place[c.ordinal()][1] = Float.parseFloat(v[1]);
                place[c.ordinal()][2] = Float.parseFloat(v[2]);
                shown[c.ordinal()] = v.length < 4 || !v[3].equals("0");
                if (v.length >= 7) {  // (look and tap to hold: layouts from before them have neither)
                    shape[c.ordinal()] = Math.max(0, Math.min(SHAPES.length - 1, Integer.parseInt(v[4])));
                    icon[c.ordinal()] = Math.max(0, Math.min(ICONS.length - 1, Integer.parseInt(v[5])));
                    hold[c.ordinal()] = v[6].equals("1");
                }
                if (v.length >= 9) {
                    alpha[c.ordinal()] = Math.max(10, Math.min(100, Integer.parseInt(v[7])));
                    color[c.ordinal()] = Math.max(0, Math.min(COLORS.length - 1, Integer.parseInt(v[8])));
                }
                if (v.length >= 11) {
                    outline[c.ordinal()] = Math.max(0, Math.min(300, Integer.parseInt(v[9])));
                    fit[c.ordinal()] = v[10].equals("1");
                }
            } catch (RuntimeException ignored) {
                // (un control que ya no existe, o un número roto: queda el de siempre)
            }
        }
        for (Ctl c : Ctl.values()) {
            label[c.ordinal()] = prefs.getString("label_" + c.name(), null);
            image[c.ordinal()] = new java.io.File(images, c.name() + ".png").isFile();
        }
        // Layouts saved before camera swipe had the right stick on: hide it once, like a new install
        if (layoutVersion < 2) shown[Ctl.RSTICK.ordinal()] = false;
        if (layoutVersion == 2) {
            float[] radial = place[Ctl.HUD_RADIAL.ordinal()], shortcut = place[Ctl.HUD_SHORTCUT.ordinal()];
            radial[0] = RiseRadialLayout.migrateX(radial[0]); radial[1] = RiseRadialLayout.migrateY(radial[1]);
            shortcut[0] = RiseShortcutLayout.migrateX(shortcut[0]); shortcut[1] = RiseShortcutLayout.migrateY(shortcut[1]);
        }
        clampHudPositions();
        loadActionBars();
        if (layoutVersion == 2) edit().apply();
    }

    private void clampHudPositions() {
        float[] map = place[Ctl.HUD_MAP.ordinal()], items = place[Ctl.HUD_ITEMS.ordinal()];
        map[0] = RiseMapLayout.x(map[0]); map[1] = RiseMapLayout.y(map[1]);
        items[0] = RiseItemBarLayout.x(items[0]); items[1] = RiseItemBarLayout.y(items[1]);
        float[] wirebug = place[Ctl.HUD_WIREBUG.ordinal()], scroll = place[Ctl.HUD_SCROLL.ordinal()];
        wirebug[0] = RiseWirebugLayout.x(wirebug[0]); wirebug[1] = RiseWirebugLayout.y(wirebug[1]);
        scroll[0] = RiseWeaponScrollLayout.x(scroll[0]); scroll[1] = RiseWeaponScrollLayout.y(scroll[1]);
        float[] radial = place[Ctl.HUD_RADIAL.ordinal()], shortcut = place[Ctl.HUD_SHORTCUT.ordinal()];
        radial[0] = RiseRadialLayout.x(radial[0]); radial[1] = RiseRadialLayout.y(radial[1]);
        shortcut[0] = RiseShortcutLayout.x(shortcut[0]); shortcut[1] = RiseShortcutLayout.y(shortcut[1]);
        float[] ammo = place[Ctl.HUD_AMMO.ordinal()];
        RiseHudEditor.move(Ctl.HUD_AMMO, ammo[0], ammo[1], 0, 0, 1, 1, ammo);
    }

    private void loadActionBars() {
        activeActionBar = clampInt(prefs.getInt("action_bar_active", 0), 0, ACTION_BARS - 1);
        boolean found = false;
        for (int i = 0; i < ACTION_BARS; i++) {
            actionBarName[i] = cleanActionBarName(prefs.getString("action_bar_name_" + i, null));
            actionBarLayout[i] = prefs.getString("action_bar_layout_" + i, null);
            found |= actionBarLayout[i] != null;
            for (int k = 0; k < COMBOS; k++)
                actionBarCombo[i][k] = prefs.getLong("action_bar_combo_" + i + "_" + k,
                        i == activeActionBar ? combo[k] : 0);
        }
        if (!found) {
            activeActionBar = 0;
            captureActionBar();
            return;
        }
        if (actionBarLayout[0] == null) {
            actionBarLayout[0] = actionBarSnapshot();
            System.arraycopy(combo, 0, actionBarCombo[0], 0, COMBOS);
        }
        restoreActionBar();
        captureActionBar();
    }

    private String actionBarSnapshot() {
        StringBuilder b = new StringBuilder();
        for (Ctl c : Ctl.values()) {
            int k = c.ordinal();
            b.append(c.name()).append(':').append(place[k][0]).append(',').append(place[k][1]).append(',')
                    .append(place[k][2]).append(',').append(shown[k] ? '1' : '0').append(',').append(shape[k]).append(',')
                    .append(icon[k]).append(',').append(hold[k] ? '1' : '0').append(',').append(alpha[k]).append(',')
                    .append(color[k]).append(',').append(outline[k]).append(',').append(fit[k] ? '1' : '0').append(';');
            if (label[k] != null) b.append("@label.").append(c.name()).append(':')
                    .append(java.util.Base64.getEncoder().encodeToString(label[k].getBytes(java.nio.charset.StandardCharsets.UTF_8))).append(';');
        }
        b.append("@wheels:");
        for (int i = 0; i < WHEELS; i++) b.append(wheelEnabled[i] ? '1' : '0').append(i + 1 == WHEELS ? ';' : ',');
        for (int i = 0; i < WHEELS; i++) {
            b.append("@wheel").append(i).append(':');
            for (int j = 0; j < WHEEL_BUTTONS; j++)
                b.append(wheelCombo[i][j]).append(j + 1 == WHEEL_BUTTONS ? ';' : ',');
        }
        return b.toString();
    }

    private void applyActionBarLayout(String snapshot) {
        if (snapshot == null) return;
        resetWheels();
        Arrays.fill(label, null);
        boolean[] wirebugs = new boolean[3];
        boolean palamute = false, autoRunR = false, ammo = false, wirebugXa = false;
        for (String item : snapshot.split(";")) {
            String[] kv = item.split(":", 2);
            if (kv.length != 2) continue;
            String[] v = kv[1].split(",");
            try {
                if (kv[0].startsWith("@label.")) {
                    label[Ctl.valueOf(kv[0].substring(7)).ordinal()] = new String(java.util.Base64.getDecoder().decode(kv[1]),
                            java.nio.charset.StandardCharsets.UTF_8);
                } else if (kv[0].equals("@wheels") && v.length == WHEELS) {
                    for (int i = 0; i < WHEELS; i++) wheelEnabled[i] = v[i].equals("1");
                } else if (kv[0].startsWith("@wheel") && v.length == WHEEL_BUTTONS) {
                    int wheel = Integer.parseInt(kv[0].substring(6));
                    if (wheel < 0 || wheel >= WHEELS) continue;
                    for (int i = 0; i < WHEEL_BUTTONS; i++) {
                        int mapping = Integer.parseInt(v[i]);
                        wheelCombo[wheel][i] = mapping >= 0 && mapping <= COMBOS ? mapping : 0;
                    }
                } else {
                    Ctl c = Ctl.valueOf(kv[0]);
                    if (v.length < 11) continue;
                    int k = c.ordinal();
                    place[k][0] = clampFloat(Double.parseDouble(v[0]), HOME[k][0], 0.02, 0.98);
                    place[k][1] = clampFloat(Double.parseDouble(v[1]), HOME[k][1], 0.03, 0.97);
                    place[k][2] = clampFloat(Double.parseDouble(v[2]), HOME[k][2], 0.5, 2.5);
                    shown[k] = v[3].equals("1");
                    shape[k] = clampInt(Integer.parseInt(v[4]), 0, SHAPES.length - 1);
                    icon[k] = clampInt(Integer.parseInt(v[5]), 0, ICONS.length - 1);
                    hold[k] = v[6].equals("1");
                    alpha[k] = clampInt(Integer.parseInt(v[7]), 10, 100);
                    color[k] = clampInt(Integer.parseInt(v[8]), 0, COLORS.length - 1);
                    outline[k] = clampInt(Integer.parseInt(v[9]), 0, 300);
                    fit[k] = v[10].equals("1");
                    if (c == Ctl.WIREBUG_A) wirebugs[0] = true;
                    if (c == Ctl.WIREBUG_X) wirebugs[1] = true;
                    if (c == Ctl.WIREBUG_B) wirebugs[2] = true;
                    if (c == Ctl.PALAMUTE) palamute = true;
                    if (c == Ctl.AUTO_RUN_R) autoRunR = true;
                    if (c == Ctl.HUD_AMMO) ammo = true;
                    if (c == Ctl.WIREBUG_XA) wirebugXa = true;
                }
            } catch (RuntimeException ignored) {
                // A damaged stored profile leaves that part of the current layout unchanged.
            }
        }
        if (!wirebugs[0]) resetControl(Ctl.WIREBUG_A);
        if (!wirebugs[1]) resetControl(Ctl.WIREBUG_X);
        if (!wirebugs[2]) resetControl(Ctl.WIREBUG_B);
        if (!palamute) resetControl(Ctl.PALAMUTE);
        if (!autoRunR) resetControl(Ctl.AUTO_RUN_R);
        if (!ammo) resetControl(Ctl.HUD_AMMO);
        if (!wirebugXa) resetControl(Ctl.WIREBUG_XA);
        clampHudPositions();
    }

    private void resetWheels() {
        Arrays.fill(wheelEnabled, false);
        for (int[] mapping : wheelCombo)
            for (int i = 0; i < WHEEL_BUTTONS; i++) mapping[i] = i + 1;
    }

    private void captureActionBar() {
        activeActionBar = clampInt(activeActionBar, 0, ACTION_BARS - 1);
        actionBarLayout[activeActionBar] = actionBarSnapshot();
        System.arraycopy(combo, 0, actionBarCombo[activeActionBar], 0, COMBOS);
    }

    void restoreActionBar() {
        if (activeActionBar < 0 || activeActionBar >= actionBarCount()
                || actionBarLayout[activeActionBar] == null) activeActionBar = 0;
        if (actionBarLayout[activeActionBar] != null) {
            applyActionBarLayout(actionBarLayout[activeActionBar]);
            System.arraycopy(actionBarCombo[activeActionBar], 0, combo, 0, COMBOS);
        }
    }

    void useActionBar(int slot) {
        if (slot < 0 || slot >= actionBarCount()) throw new IllegalArgumentException("action bar slot");
        if (slot == activeActionBar) return;
        captureActionBar();
        if (actionBarLayout[slot] == null) {
            actionBarLayout[slot] = actionBarLayout[0];
            if (actionBarLayout[slot] == null) actionBarLayout[slot] = actionBarSnapshot();
            Arrays.fill(actionBarCombo[slot], 0);
        }
        activeActionBar = slot;
        applyActionBarLayout(actionBarLayout[slot]);
        System.arraycopy(actionBarCombo[slot], 0, combo, 0, COMBOS);
        imageVersion++;
        save();
    }

    void save() {
        edit().apply();
    }

    // Written before returning (the app is going to the background, or the editor closed)
    void saveNow() {
        edit().commit();
    }

    private SharedPreferences.Editor edit() {
        StringBuilder layout = new StringBuilder();
        for (Ctl c : Ctl.values()) {
            float[] p = place[c.ordinal()];
            layout.append(c.name()).append(':').append(p[0]).append(',').append(p[1]).append(',').append(p[2]).append(',')
                    .append(shown[c.ordinal()] ? '1' : '0').append(',').append(shape[c.ordinal()]).append(',')
                    .append(icon[c.ordinal()]).append(',').append(hold[c.ordinal()] ? '1' : '0').append(',')
                    .append(alpha[c.ordinal()]).append(',').append(color[c.ordinal()]).append(',')
                    .append(outline[c.ordinal()]).append(',').append(fit[c.ordinal()] ? '1' : '0').append(';');
        }
        SharedPreferences.Editor e = prefs.edit();
        e.putBoolean("tactil", touchOn).putInt("opacidad", opacity).putInt("tamano", size).putInt("vibracion", vibration)
                .putInt("wireLead",wireLead)
                .putInt("sprintDistance",sprintDistance).putInt("cancelRadius",cancelRadius).putBoolean("runLock",runLock)
                .putBoolean("deslizar", slide).putInt("zona_tactil", touchDeadzone).putBoolean("toque_stick", stickPress)
                .putInt("zona_mando", padDeadzone).putInt("gatillo", trigger).putInt("stick_derecho", rightAxes)
                .putBoolean("camera_swipe", cameraSwipe)
                .putBoolean("button_camera_swipe", buttonCameraSwipe)
                .putInt("swipe_speed", swipeSpeed)
                .putBoolean("auto_zr", autoZr)
                .putBoolean("grid", grid)
                .putBoolean("floating_left_stick", floatingLeftStick)
                .putBoolean("android_back_settings", androidBackOpensSettings)
                .putBoolean("hide_on_pad", hideOnPad)
                .putString("disposicion", layout.toString()).putInt("layout_version", 3);
        for (int i = 0; i < COMBOS; i++)
            e.putLong("combo" + i, combo[i]).putLong("combo_mando" + i, comboPad[i]).putInt("combo_key" + i, comboKey[i]);
        for (Ctl c : Ctl.values()) {
            String l = label[c.ordinal()];
            if (l == null || l.isEmpty()) e.remove("label_" + c.name());
            else e.putString("label_" + c.name(), l);
        }
        for (int i = 0; i < BUTTONS.length; i++) e.putInt("map_key" + i, mapKey[i]);
        captureActionBar();
        e.putInt("action_bar_active", activeActionBar);
        for (int i = 0; i < ACTION_BARS; i++) {
            if (actionBarName[i] == null) e.remove("action_bar_name_" + i);
            else e.putString("action_bar_name_" + i, actionBarName[i]);
            if (actionBarLayout[i] == null) e.remove("action_bar_layout_" + i);
            else e.putString("action_bar_layout_" + i, actionBarLayout[i]);
            for (int k = 0; k < COMBOS; k++)
                e.putLong("action_bar_combo_" + i + "_" + k, actionBarCombo[i][k]);
        }
        return e;
    }

    // A control's picture (a PNG the app made from the player's image, at most 256 pixels a side)
    java.io.File imageFile(Ctl c) {
        java.io.File override = optional().controlImage(c);
        return override != null ? override : new java.io.File(images, c.name() + ".png");
    }

    void setImage(Ctl c, android.graphics.Bitmap bitmap) throws java.io.IOException {
        java.io.File target = imageFile(c);
        target.getParentFile().mkdirs();
        java.io.File tmp = new java.io.File(target.getParentFile(), c.name() + ".png.new");
        try (java.io.FileOutputStream out = new java.io.FileOutputStream(tmp)) {
            if (!bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, out)) throw new java.io.IOException("PNG");
        }
        if (!tmp.renameTo(target)) throw new java.io.IOException("rename");
        image[c.ordinal()] = true;
        imageVersion++;
        java.io.File base = new java.io.File(images, c.name() + ".png");
        if (!target.equals(base)) {
            images.mkdirs();
            java.nio.file.Files.copy(target.toPath(), base.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING);
        }
    }

    void clearImage(Ctl c) {
        imageFile(c).delete();
        new java.io.File(images, c.name() + ".png").delete();
        image[c.ordinal()] = false;
        imageVersion++;
    }

    // ---- export / import (a .zip: layout.json and the pictures) ---------------------------------------------------------

    // Everything about the touch controls: what shows, where, how it looks, the combos and their controller buttons
    org.json.JSONObject toJson() throws org.json.JSONException {
        captureActionBar();
        org.json.JSONObject o = new org.json.JSONObject();
        o.put("format", "mhrise-touch-layout").put("version", 1);
        o.put("wireLead",wireLead);
        o.put("sprintDistance",sprintDistance).put("cancelRadius",cancelRadius).put("runLock",runLock);
        o.put("opacity", opacity).put("size", size).put("slide", slide).put("stickPress", stickPress)
                .put("cameraSwipe", cameraSwipe)
                .put("buttonCameraSwipe", buttonCameraSwipe)
                .put("swipeSpeed", swipeSpeed).put("touchDeadzone", touchDeadzone)
                .put("autoZr", autoZr)
                .put("floatingLeftStick", floatingLeftStick);
        org.json.JSONObject controls = new org.json.JSONObject();
        for (Ctl c : Ctl.values()) {
            int k = c.ordinal();
            org.json.JSONObject e = new org.json.JSONObject();
            e.put("x", place[k][0]).put("y", place[k][1]).put("scale", place[k][2]).put("shown", shown[k])
                    .put("shape", shape[k]).put("icon", icon[k]).put("hold", hold[k]).put("alpha", alpha[k])
                    .put("color", color[k]).put("image", image[k]).put("outline", outline[k]).put("fit", fit[k]);
            if (label[k] != null) e.put("label", label[k]);
            if (c.combo())
                e.put("buttons", combo[c.comboIndex()]).put("pad", comboPad[c.comboIndex()]).put("key", comboKey[c.comboIndex()]);
            controls.put(c.name(), e);
        }
        o.put("controls", controls);
        o.put("activeActionBar", activeActionBar);
        org.json.JSONArray bars = new org.json.JSONArray();
        for (int i = 0; i < ACTION_BARS; i++) {
            org.json.JSONArray buttons = new org.json.JSONArray();
            for (int k = 0; k < COMBOS; k++) buttons.put(actionBarCombo[i][k]);
            org.json.JSONObject bar = new org.json.JSONObject();
            if (actionBarName[i] != null) bar.put("name", actionBarName[i]);
            if (actionBarLayout[i] != null) bar.put("layout", actionBarLayout[i]);
            bar.put("buttons", buttons);
            bars.put(bar);
        }
        o.put("actionBars", bars);
        org.json.JSONObject extensions = new org.json.JSONObject();
        optional().exportTo(extensions);
        o.put("optionalModules", extensions);
        return o;
    }

    // After an import put the pictures in place (or took them away)
    void rescanImages() {
        for (Ctl c : Ctl.values()) image[c.ordinal()] = imageFile(c).isFile();
        imageVersion++;
    }

    java.io.File imagesDir() { return images; }

    void mirrorOptionalImages() throws java.io.IOException {
        images.mkdirs();
        for (Ctl c : Ctl.values()) {
            java.io.File source = imageFile(c), base = new java.io.File(images, c.name() + ".png");
            if (source.equals(base)) continue;
            if (source.isFile()) java.nio.file.Files.copy(source.toPath(), base.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING);
            else java.nio.file.Files.deleteIfExists(base.toPath());
        }
    }

    // What toJson wrote (another phone's too: places are fractions of the screen). Unknown controls are skipped and
    // missing ones keep their place; the pictures are put in place by the caller.
    void fromJson(org.json.JSONObject o) throws org.json.JSONException {
        if (!"mhrise-touch-layout".equals(o.optString("format"))) throw new org.json.JSONException("not a layout");
        opacity = clampInt(o.optInt("opacity", opacity), 20, 100);
        size = clampInt(o.optInt("size", size), 60, 160);
        slide = o.optBoolean("slide", slide);
        stickPress = o.optBoolean("stickPress", stickPress);
        cameraSwipe = o.optBoolean("cameraSwipe", cameraSwipe);
        buttonCameraSwipe = o.optBoolean("buttonCameraSwipe", buttonCameraSwipe);
        swipeSpeed = clampInt(o.optInt("swipeSpeed", swipeSpeed), 25, 500);
        wireLead = clampInt(o.optInt("wireLead",wireLead),0,180);
        sprintDistance = clampInt(o.optInt("sprintDistance",sprintDistance),110,240);
        cancelRadius = clampInt(o.optInt("cancelRadius",cancelRadius),15,40);
        runLock = o.optBoolean("runLock",runLock);
        touchDeadzone = clampInt(o.optInt("touchDeadzone", touchDeadzone), 0, 50);
        autoZr = o.optBoolean("autoZr", autoZr);
        floatingLeftStick = o.optBoolean("floatingLeftStick", floatingLeftStick);
        org.json.JSONObject controls = o.getJSONObject("controls");
        for (Ctl c : Ctl.values()) {
            org.json.JSONObject e = controls.optJSONObject(c.name());
            if (e == null && c == Ctl.HUD_SCROLL) e = controls.optJSONObject("HUD_QUEST");
            if (e == null) continue;
            int k = c.ordinal();
            place[k][0] = clampFloat(e.optDouble("x", place[k][0]), HOME[k][0], 0.02, 0.98);
            place[k][1] = clampFloat(e.optDouble("y", place[k][1]), HOME[k][1], 0.03, 0.97);
            place[k][2] = clampFloat(e.optDouble("scale", place[k][2]), HOME[k][2], 0.5, 2.5);
            shown[k] = e.optBoolean("shown", c.combo() || shown[k]);
            shape[k] = clampInt(e.optInt("shape", 0), 0, SHAPES.length - 1);
            icon[k] = clampInt(e.optInt("icon", 0), 0, ICONS.length - 1);
            hold[k] = e.optBoolean("hold", false);
            alpha[k] = clampInt(e.optInt("alpha", 100), 10, 100);
            color[k] = clampInt(e.optInt("color", 0), 0, COLORS.length - 1);
            label[k] = e.has("label") ? e.getString("label") : null;
            outline[k] = clampInt(e.optInt("outline", 100), 0, 300);
            fit[k] = e.optBoolean("fit", false);
            if (c.combo()) {
                combo[c.comboIndex()] = e.optLong("buttons", 0);
                comboPad[c.comboIndex()] = e.optLong("pad", 0);
                comboKey[c.comboIndex()] = e.optInt("key", 0);
            }
        }
        readActionBars(o);
        clampHudPositions();
        optional().importFrom(o.optJSONObject("optionalModules"), o);
    }

    private void readActionBars(org.json.JSONObject o) throws org.json.JSONException {
        resetWheels();
        Arrays.fill(actionBarName, null);
        Arrays.fill(actionBarLayout, null);
        for (long[] values : actionBarCombo) Arrays.fill(values, 0);
        activeActionBar = clampInt(o.optInt("activeActionBar", 0), 0, ACTION_BARS - 1);
        org.json.JSONArray bars = o.optJSONArray("actionBars");
        if (bars == null) {
            activeActionBar = 0;
            captureActionBar();
            return;
        }
        for (int i = 0; i < Math.min(ACTION_BARS, bars.length()); i++) {
            org.json.JSONObject bar = bars.optJSONObject(i);
            if (bar == null) continue;
            actionBarName[i] = cleanActionBarName(bar.optString("name", null));
            String layout = bar.optString("layout", null);
            actionBarLayout[i] = "null".equals(layout) ? null : layout;
            org.json.JSONArray buttons = bar.optJSONArray("buttons");
            if (buttons != null)
                for (int k = 0; k < Math.min(COMBOS, buttons.length()); k++) actionBarCombo[i][k] = buttons.optLong(k, 0);
        }
        if (actionBarLayout[0] == null) {
            actionBarLayout[0] = actionBarSnapshot();
            System.arraycopy(combo, 0, actionBarCombo[0], 0, COMBOS);
        }
        restoreActionBar();
        captureActionBar();
    }

    private static int clampInt(int v, int lo, int hi) { return Math.max(lo, Math.min(hi, v)); }
    private static float clampFloat(double value, double fallback, double lo, double hi) {
        return (float) Math.max(lo, Math.min(hi, Double.isFinite(value) ? value : fallback));
    }

    // The console buttons a touch button presses (0: a stick, the d-pad, the menu, or an empty combo)
    long buttons(Ctl c) {
        if (c.wirebug() && !optional().wirebugControlsEnabled()) return 0;
        switch (c) {
            case A: return A;
            case B: return B;
            case X: return X;
            case Y: return Y;
            case L: return L;
            case R: return R;
            case ZL: return ZL;
            case ZR: return ZR;
            case WIREBUG_A: return ZL | A;
            case WIREBUG_X: return ZL | X;
            case WIREBUG_B: return ZL | B;
            case WIREBUG_XA: return ZL | X | A;
            case MINUS: return MINUS;
            case PLUS: return PLUS;
            case L3: return LSTICK;
            case R3: return RSTICK;
            default: return c.combo() ? combo[c.comboIndex()] : 0;
        }
    }

    // A button that presses something by itself: it can have an icon or a label, tap to hold, a copy (not the sticks,
    // the d-pad or the menu)
    static boolean isButton(Ctl c) {
        return c != null && c != Ctl.LSTICK && c != Ctl.RSTICK && c != Ctl.DPAD && c != Ctl.MENU && c != Ctl.MOD
                && c != Ctl.AUTO_ZR && c != Ctl.DPAD_TOGGLE && c != Ctl.PALAMUTE && c != Ctl.AUTO_RUN_R && !c.hud();
    }

    static boolean isStick(Ctl c) { return c == Ctl.LSTICK || c == Ctl.RSTICK; }

    static boolean isCustomIcon(Ctl c, boolean hasImage) { return hasImage && isButton(c); }

    // Whether its look was changed from the usual drawing (Edit layout: size and opacity aside)
    boolean styled(Ctl c) {
        int k = c.ordinal();
        return shape[k] != 0 || icon[k] != 0 || hold[k] || color[k] != 0 || label[k] != null || image[k] || outline[k] != 100;
    }

    // The editor's Delete: an added button goes, with its controller buttons and its look (its place is free for Add)
    void removeButton(int k) {
        combo[k] = comboPad[k] = 0;
        comboKey[k] = 0;
        int o = Ctl.COMBO1.ordinal() + k;
        place[o] = HOME[o].clone();
        shown[o] = true;
        shape[o] = icon[o] = color[o] = 0;
        hold[o] = fit[o] = false;
        alpha[o] = outline[o] = 100;
        label[o] = null;
        if (image[o]) clearImage(Ctl.values()[o]);
    }

    void setCombo(int k, long buttons, long pad) {
        if (combo[k] == 0 && buttons != 0) shown[Ctl.COMBO1.ordinal() + k] = true;
        combo[k] = buttons;
        comboPad[k] = buttons == 0 ? 0 : pad;
    }

    boolean onWheel(Ctl control) {
        return control.combo() && optional().actionWheel.assigned(this, control.comboIndex());
    }

    // Add and Copy need a free standalone slot, not an empty branch reserved by the layout.
    int freeCombo() {
        for (int i = 0; i < COMBOS; i++)
            if (combo[i] == 0 && !optional().actionWheel.assigned(this, i)) return i;
        return -1;
    }

    // Los combos del mando para el loader: pares (botones del mando, botones que pulsa), los de dos botones primero
    long[] padCombos() {
        long[] out = new long[COMBOS * 2];
        int n = 0;
        for (int pass = 0; pass < 2; pass++)
            for (int i = 0; i < COMBOS; i++) {
                if (comboPad[i] == 0 || combo[i] == 0) continue;
                boolean two = Long.bitCount(comboPad[i]) > 1;
                if ((pass == 0) != two) continue;
                out[n++] = comboPad[i];
                out[n++] = combo[i];
            }
        return appendBindings(java.util.Arrays.copyOf(out, n), optional().padCombos(), true);
    }

    // The button mapping for the loader: pairs (keycode, the buttons it presses)
    long[] padMapping() {
        long[] out = new long[(BUTTONS.length + COMBOS) * 2];
        int n = 0;
        for (int i = 0; i < BUTTONS.length; i++) {
            if (mapKey[i] == 0) continue;
            out[n++] = mapKey[i];
            out[n++] = BUTTONS[i];
        }
        for (int i = 0; i < COMBOS; i++) {  // (an added button's or a combo's key: it presses all of its buttons)
            if (comboKey[i] == 0 || combo[i] == 0) continue;
            out[n++] = comboKey[i];
            out[n++] = combo[i];
        }
        return appendBindings(java.util.Arrays.copyOf(out, n), optional().keyCombos(), false);
    }

    private static long[] appendBindings(long[] base, long[] extra, boolean chords) {
        long[] result = java.util.Arrays.copyOf(extra, base.length + extra.length);
        int size = extra.length;
        for (int i = 0; i < base.length; i += 2) {
            boolean replaced = false;
            if (!chords) for (int k = 0; k < extra.length; k += 2) if (extra[k] == base[i]) replaced = true;
            if (!replaced) { result[size++] = base[i]; result[size++] = base[i + 1]; }
        }
        result = java.util.Arrays.copyOf(result, size);
        if (chords) {
            for (int i = 2; i < result.length; i += 2) {
                long key = result[i], value = result[i + 1];
                int at = i;
                while (at >= 2 && Long.bitCount(result[at - 2]) < Long.bitCount(key)) {
                    result[at] = result[at - 2]; result[at + 1] = result[at - 1]; at -= 2;
                }
                result[at] = key; result[at + 1] = value;
            }
        }
        return result;
    }

    // A controller key's name in the menu ("A", "L1", "Start", "D-pad up"…)
    static String keyName(int keycode) {
        switch (keycode) {
            case android.view.KeyEvent.KEYCODE_DPAD_UP: return "D-pad up";
            case android.view.KeyEvent.KEYCODE_DPAD_DOWN: return "D-pad down";
            case android.view.KeyEvent.KEYCODE_DPAD_LEFT: return "D-pad left";
            case android.view.KeyEvent.KEYCODE_DPAD_RIGHT: return "D-pad right";
            case android.view.KeyEvent.KEYCODE_BUTTON_THUMBL: return "Left stick press";
            case android.view.KeyEvent.KEYCODE_BUTTON_THUMBR: return "Right stick press";
            case android.view.KeyEvent.KEYCODE_BACK: return "Back";
            default:
        }
        String s = android.view.KeyEvent.keyCodeToString(keycode);
        if (s.startsWith("KEYCODE_")) s = s.substring(8);
        if (s.startsWith("BUTTON_")) s = s.substring(7);
        if (s.length() <= 2) return s;
        return s.charAt(0) + s.substring(1).toLowerCase(java.util.Locale.ROOT).replace('_', ' ');
    }
}
