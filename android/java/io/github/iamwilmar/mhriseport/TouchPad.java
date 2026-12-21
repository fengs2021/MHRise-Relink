package io.github.iamwilmar.mhriseport;

import android.annotation.SuppressLint;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.Rect;
import android.graphics.RectF;
import android.graphics.RenderNode;
import android.os.SystemClock;
import android.view.Choreographer;
import android.view.MotionEvent;
import android.view.View;

import io.github.iamwilmar.mhriseport.Controls.Ctl;

// Los controles táctiles, en una ventana transparente encima del juego (GameActivity): la disposición tradicional de un
// mando con todo (los dos sticks, la cruceta, A B X Y, L R ZL ZR, − +, L3 y R3) y los combos que haya. Cada dedo es de
// un control: un botón se pulsa mientras el dedo esté encima, un stick sigue al dedo desde su centro, y un toque corto en
// un stick (sin moverlo) es L3 / R3. Con "deslizar" un dedo que pasa a otro botón suelta el primero y pulsa el segundo.
// Lo que no es de ningún control va al panel del HUD (nativeTouchPoint), como si no hubiera controles.
// En modo edición cada control se arrastra a su sitio; la barra de arriba cambia el tamaño del elegido, lo esconde o lo
// enseña, y lo devuelve todo a su sitio.
@SuppressLint("ViewConstructor")
final class TouchPad extends View {
    interface Host {
        void send(long buttons, int sticksOn, int cameraAxes, float lx, float ly, float rx, float ry);
        int cameraSwipe(float dx, float dy, boolean eligible);
        int gameTouchState();
        boolean radialGeometry(float[] out);
        void hudPosition(int part, float x, float y);
        void menuPoint(int action, float x, float y);
        void itemPouchPoint(int action, float x, float y);
        void touchPoint(int action, float x, float y, long timeNs, int width, int height);
        boolean modTouch(int action, int id, float screenX, float screenY);
        void tick();       // la vibración de un botón pulsado
        void openMenu();
        void editDone();
        // A control was moved, resized, hidden or reset while editing: saved right away (leaving the editor any other
        // way than Done, or the app being closed, would lose it otherwise)
        void layoutChanged();
        // The editor's Edit: a button's size, shape, icon and tap to hold (and a combo's buttons)
        void editControl(Ctl c);
        // The editor's Add: a new button (combo k, already placed in the middle); its buttons are chosen first
        void addButton(int k);
        // The MOD control: the MOD UI opens or closes
        void toggleModUi();
        // The editor's Delete took an added button away (its controller buttons too)
        void buttonRemoved();
    }

    // The MOD control is only there with Lua scripts installed (GameActivity: setModsAvailable)
    private boolean modsAvailable;

    void setModsAvailable(boolean available) {
        if (modsAvailable == available) return;
        modsAvailable = available;
        invalidate();
    }

    private boolean padConnected, revealed;

    void setPadConnected(boolean connected) {
        if (padConnected == connected) return;
        padConnected = connected;
        revealed = false;
        if (hiddenByPad()) releaseAll();
        invalidate();
    }

    private boolean hiddenByPad() { return padConnected && cfg.hideOnPad && !editing && !revealed; }

    final Controls cfg;
    private final Host host;
    private static final Ctl[] CONTROLS = Ctl.values();
    private final boolean animateControls;
    private final Appearance[] artwork = new Appearance[CONTROLS.length];
    private long dirtyGlyphs = -1L;
    private final Rect damage = new Rect();
    // Only the picture is paced; each touch event still sends its input immediately.
    private long animationFrameNs = 1_000_000_000L / 15;
    private final Choreographer.FrameCallback animationFrame = this::drawAnimatedControls;
    private boolean animationFramePending;
    private long nextAnimationFrame;

    void setRedrawFps(int fps) {
        animationFrameNs = 1_000_000_000L / Math.max(15, Math.min(60, fps));
    }

    // Per-control visual state. Layout and style changes invalidate all display lists.
    private static final class Appearance {
        boolean down, held, click;
        int dirs;
        float x, y;
        RenderNode node;

        boolean set(boolean down, boolean held, boolean click, int dirs, float x, float y) {
            if (this.down == down && this.held == held && this.click == click && this.dirs == dirs
                    && this.x == x && this.y == y) return false;
            this.down = down;
            this.held = held;
            this.click = click;
            this.dirs = dirs;
            this.x = x;
            this.y = y;
            return true;
        }
    }
    private final Glyphs glyphs = new Glyphs();
    private final Paint barPaint = new Paint(Paint.ANTI_ALIAS_FLAG), barText = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final RectF rect = new RectF();
    private final android.graphics.Bitmap wirebugAction, wirebugB;
    // The player's pictures for the controls (Controls.image), loaded once per imageVersion
    private final Picture[] pictures = new Picture[CONTROLS.length];
    private int bitmapsVersion = -1;

    Picture picture(Ctl c) {
        if (!cfg.image[c.ordinal()]) return null;
        if (bitmapsVersion != cfg.imageVersion) {
            java.util.Arrays.fill(pictures, null);
            for (Ctl x : CONTROLS)
                if (cfg.image[x.ordinal()]) {
                    Bitmap b = android.graphics.BitmapFactory.decodeFile(cfg.imageFile(x).getPath());
                    if (b != null) pictures[x.ordinal()] = new Picture(b);
                }
            bitmapsVersion = cfg.imageVersion;
        }
        return pictures[c.ordinal()];
    }

    // A picture's own shape, for touches: in each row, the first and the last pixel that isn't (nearly) see-through.
    // Between them counts as inside, so holes in the picture still take the finger. A picture with too little of it
    // visible pixels isn't used as a shape: its regular control bounds are used instead.
    static final class Picture {
        final Bitmap bitmap;
        final int[] left, right;
        final boolean usable;

        Picture(Bitmap b) {
            bitmap = b;
            int w = b.getWidth(), h = b.getHeight();
            left = new int[h];
            right = new int[h];
            int[] row = new int[w];
            long solid = 0;
            for (int y = 0; y < h; y++) {
                b.getPixels(row, 0, w, 0, y, w, 1);
                int l = -1, r = -1;
                for (int x = 0; x < w; x++)
                    if ((row[x] >>> 24) >= 40) {
                        if (l < 0) l = x;
                        r = x;
                    }
                left[y] = l;
                right[y] = r;
                if (l >= 0) solid += r - l + 1;
            }
            usable = solid > 0;
        }
    }

    // For a picture in its own shape: the touch inside it (true), outside (false), or no shape to go by (null)
    private Boolean insidePicture(Ctl c, float x, float y) {
        // (a stick's picture is its knob, which moves: the stick is touched on its base, as always)
        int k = c.ordinal();
        boolean customIcon = Controls.isCustomIcon(c, cfg.image[k]);
        if (!cfg.image[k] || Controls.isStick(c) || (!customIcon && !cfg.fit[k])) return null;
        return insidePicture(picture(c), cx(c), cy(c), radius(c), x, y);
    }

    Boolean insidePicture(Picture o, float cx, float cy, float r, float x, float y) {
        if (o == null || !o.usable) return null;
        Bitmap b = o.bitmap;
        glyphs.fitted(b, cx, cy, r);
        RectF box = glyphs.fittedBox();
        float pad = r * 0.12f;  // (a little past its edge: a thumb isn't a pixel)
        if (x < box.left - pad || x > box.right + pad || y < box.top - pad || y > box.bottom + pad) return false;
        int py = Math.max(0, Math.min(b.getHeight() - 1, (int) ((y - box.top) / box.height() * b.getHeight())));
        int px = (int) ((x - box.left) / box.width() * b.getWidth());
        int margin = Math.max(1, (int) (pad / box.width() * b.getWidth()));
        // (the row itself and its neighbours, so a pointed top or bottom isn't missed)
        for (int dy = -margin; dy <= margin; dy++) {
            int yy = py + dy;
            if (yy < 0 || yy >= b.getHeight() || o.left[yy] < 0) continue;
            if (px >= o.left[yy] - margin && px <= o.right[yy] + margin) return true;
        }
        return false;
    }

    private static final int MAX_FINGERS = 10;
    private static final class Finger {
        int id = -1;
        Ctl ctl;          // null: no es de ningún control (va al HUD, si es el primero)
        boolean hud, modWindow, radial, itemBar, buttonCameraCandidate, directButton, mapKey;
        float x0, y0, x, y;
        long down;
        boolean moved;
        long mask;        // los botones que pulsa ahora
        int dirs;         // la cruceta: los brazos
        float dx, dy;     // en edición: la distancia del dedo al centro del control
        boolean camera;   // a swipe on the game: it moves the right stick or the player camera
        int cameraAxes;
        final RiseDshGesture gesture = new RiseDshGesture();
        float lastX, lastY;
        long lastT;
    }
    // Camera swipe: a finger that drags on the game, away from the controls, turns the camera through the right stick, by
    // how fast it moves (a phone game's swipe camera; the game only has a stick to turn it with). A right-side blank
    // tap presses A. The stick goes back to the middle when the finger stops.
    private final Runnable cameraStop = () -> {
        rx = ry = 0;
        update();
    };
    private final Finger[] fingers = new Finger[MAX_FINGERS];
    private long pulse;  // L3 / R3 de un toque corto en un stick, unos instantes
    private final RiseButtonCameraSwipe buttonCameraSwipe = new RiseButtonCameraSwipe();
    private final RiseButtonPulse tapInput = new RiseButtonPulse();
    private final RiseAutoZr autoZr = new RiseAutoZr();
    private final float[] radialGeometry = new float[6];
    private boolean radialVisible;
    private final RiseFloatingStick floatingStick = new RiseFloatingStick();
    private final RiseTouchOutput output = new RiseTouchOutput();
    private final float[] publishedHud = new float[RiseHudEditor.PART_COUNT * 2];
    private int gameState = RiseGameState.MENU;
    private boolean inputActive = true;
    private final Runnable assistPoll = () -> {
        pollGameState();
        update();
    };

    void setInputActive(boolean active) {
        inputActive = active;
        removeCallbacks(assistPoll);
        if (active) post(assistPoll);
        else releaseAll();
    }

    private void pollGameState() {
        int next = host.gameTouchState();
        boolean controlsWereVisible = cfg.optional().controlsVisible();
        if (((next ^ gameState) & (RiseGameState.VILLAGE | RiseGameState.CAN_RUN | RiseGameState.WIREBUG_MODIFIERS)) != 0) invalidate();
        if (((next ^ gameState) & (RiseGameState.MENU | RiseGameState.HUNT_HUD | RiseGameState.ITEM_POUCH | RiseGameState.VILLAGE)) != 0) {
            cfg.optional().reset();
            buttonCameraSwipe.cancel();
            tapInput.cancel();
            cfg.optional().radialTouchCancel();
            for (Finger f : fingers) {
                if (f.id >= 0 && f.directButton) {
                    releaseButtonCamera(f);
                    f.ctl = null;
                    f.mask = 0;
                }
                if (f.id < 0 || f.ctl != null || f.modWindow) continue;
                if (f.itemBar) { f.id = -1; f.itemBar = false; continue; }
                if (f.hud) host.touchPoint(MotionEvent.ACTION_CANCEL, f.x, f.y,
                        SystemClock.uptimeMillis() * 1_000_000L, getWidth(), getHeight());
                if (f.camera) rx = ry = 0;
                f.id = -1;
                f.hud = f.camera = f.radial = f.itemBar = false;
                f.buttonCameraCandidate = false;
                f.gesture.cancel();
            }
        }
        gameState = next;
        boolean sceneChanged = cfg.optional().onGameState(cfg, next);
        if (sceneChanged || controlsWereVisible != cfg.optional().controlsVisible()) {
            releaseAll();
            cfg.imageVersion++;
            if (sceneChanged) host.buttonRemoved(); // Republish this scene's controller mappings too.
            invalidate();
        }
        pollRadialGeometry();
    }

    private void pollRadialGeometry() {
        radialVisible = host.radialGeometry(radialGeometry);
        if (radialVisible) refreshRadialViewport();
    }
    private final boolean[] latched = new boolean[Ctl.values().length];  // tap to hold: pressed until tapped again
    private float lx, ly, rx, ry;
    private int sticksOn;

    boolean editing;
    private Ctl selected;

    private static android.graphics.Bitmap wirebugIcon(Context context, String asset) {
        try (java.io.InputStream in = context.getAssets().open(asset)) {
            return android.graphics.BitmapFactory.decodeStream(in);
        } catch (java.io.IOException ignored) {
            return null;
        }
    }

    TouchPad(Context context, Controls cfg, Host host) {
        this(context, cfg, host, !(context instanceof GameActivity &&
                new Ini(SettingsMenu.gameFolder((GameActivity) context)).on("static_touch_panel")));
    }

    TouchPad(Context context, Controls cfg, Host host, boolean animateControls) {
        super(context);
        this.cfg = cfg;
        this.host = host;
        this.animateControls = animateControls;
        wirebugAction = wirebugIcon(context, "wirebug_action.png");
        wirebugB = wirebugIcon(context, "wirebug_b.png");
        java.util.Arrays.fill(publishedHud, Float.NaN);
        for (int k = 0; k < artwork.length; ++k) artwork[k] = new Appearance();
        for (int i = 0; i < MAX_FINGERS; i++) fingers[i] = new Finger();
        barText.setTextAlign(Paint.Align.CENTER);
        barText.setColor(Glyphs.CREAM);
    }

    // ---- dónde y cómo de grande es cada control ---------------------------------------------------------------------

    private float unit() { return getHeight() * cfg.size / 100f; }
    private boolean floatingMode() {
        return !editing && cfg.touchOn && !hiddenByPad() && cfg.floatingLeftStick && cfg.shown[Ctl.LSTICK.ordinal()]
                && cfg.optional().controlsVisible()
                && (gameState & (RiseGameState.MENU | RiseGameState.ITEM_POUCH)) == 0;
    }
    float cx(Ctl c) {
        if (c.hud()) {
            refreshContent();
            return RiseHudEditor.screenX(c, cfg.place[c.ordinal()][0], contentLeft, contentRight);
        }
        return c == Ctl.LSTICK && floatingMode() && floatingStick.active()
                ? floatingStick.x() : cfg.place[c.ordinal()][0] * getWidth();
    }
    float cy(Ctl c) {
        if (c.hud()) {
            refreshContent();
            return RiseHudEditor.screenY(c, cfg.place[c.ordinal()][1], contentTop, contentBottom);
        }
        return c == Ctl.LSTICK && floatingMode() && floatingStick.active()
                ? floatingStick.y() : cfg.place[c.ordinal()][1] * getHeight();
    }

    void applyLayout() {
        releaseAll();
        invalidate();
    }

    private void publishHudLayout() {
        for (int i = 0; i < RiseHudEditor.PART_COUNT; i++) {
            Ctl part = RiseHudEditor.part(i);
            if (part == Ctl.HUD_MAP && !cfg.optional().hudAdjustmentAvailable()) continue;
            float[] p = cfg.place[part.ordinal()];
            if (part == Ctl.HUD_AMMO) RiseHudEditor.move(part, p[0], p[1], 0, 0, 1, 1, p);
            float dx = part == Ctl.HUD_MAP ? p[0] : p[0] - RiseHudEditor.homeX(part);
            float dy = part == Ctl.HUD_MAP ? p[1] : p[1] - RiseHudEditor.homeY(part);
            if (publishedHud[2 * i] == dx && publishedHud[2 * i + 1] == dy) continue;
            host.hudPosition(i, dx, dy);
            publishedHud[2 * i] = dx; publishedHud[2 * i + 1] = dy;
        }
    }
    private float scale(Ctl c) { return cfg.place[c.ordinal()][2]; }

    // El radio de un control (el de la mitad de su ancho para L, R, ZL y ZR)
    float radius(Ctl c) {
        float u = unit() * scale(c);
        switch (c) {
            case LSTICK: case RSTICK: return 0.15f * u;
            case DPAD: return 0.13f * u;
            case L: case R: return 0.075f * u;
            case ZL: case ZR: return 0.06f * u;
            case MINUS: case PLUS: case MENU: case MOD: case L3: case R3: return 0.042f * u;
            case A: case B: case X: case Y: return 0.062f * u;
            default: return 0.06f * u;  // combos
        }
    }

    private boolean active(Ctl c) {
        boolean hudEditing = editing && cfg.optional().hudAdjustmentEditing();
        if (hudEditing) {
            if (c == Ctl.HUD_MAP) refreshContent();
            return c.hud() && RiseHudEditor.available(c);
        }
        if (c.hud()) return false;
        if (c == Ctl.MENU) return true;  // (siempre: es la forma de volver a encender los demás)
        if (!cfg.touchOn || hiddenByPad()) return false;
        if (!editing && !cfg.optional().controlsVisible() && c != Ctl.MOD && c != Ctl.B && c != Ctl.X && c != Ctl.Y)
            return false;
        if (c == Ctl.PALAMUTE && !cfg.optional().rideVisible(gameState, editing)) return false;
        if (c.wirebug() && !cfg.optional().wirebugControlsEnabled()) return false;
        if (c == Ctl.AUTO_ZR && cfg.optional().autoRunState() >= 0) return false;
        if (c == Ctl.AUTO_RUN_R && cfg.optional().autoRunState() < 0) return false;
        if (c == Ctl.MOD && !modsAvailable) return false;
        if (c.combo() && (cfg.combo[c.comboIndex()] == 0 || cfg.onWheel(c))) return false;
        return cfg.shown[c.ordinal()] || editing;
    }

    void startEditing(boolean hud) {
        releaseAll();
        cfg.optional().hudAdjustmentEditing(hud && cfg.optional().hudAdjustmentAvailable());
        editing = true;
        selected = null;
        invalidate();
    }

    // El control bajo un punto: el más cercano a su centro entre los que lo tienen dentro (un poco más grandes de lo
    // que se ven, que un pulgar no es fino); null si ninguno
    private Ctl hit(float x, float y) {
        Ctl best = null;
        Ctl hud = null;
        float bestD = Float.MAX_VALUE;
        for (Ctl c : CONTROLS) {
            if (!active(c) || (!editing && !cfg.shown[c.ordinal()])) continue;
            if (c == Ctl.LSTICK && floatingMode()) continue;
            if (c.hud()) {
                if (hudBox(c).contains(x, y)) hud = c;
                continue;
            }
            float r = radius(c), dx = x - cx(c), dy = y - cy(c);
            final int shape = cfg.shape[c.ordinal()];
            final boolean pill = (c == Ctl.L || c == Ctl.R) && shape == 0;
            float reach = c == Ctl.LSTICK || c == Ctl.RSTICK ? r * 1.35f : pill ? r * 1.15f : r * 1.25f;
            if (pill) dy *= 2.0f;  // (una pastilla: más ancha que alta)
            float d = shape >= 2 && c != Ctl.DPAD ? Math.max(Math.abs(dx), Math.abs(dy))  // (a square)
                                                         : (float) Math.hypot(dx, dy);
            Boolean picture = insidePicture(c, x, y);
            if (picture != null) {
                if (!picture) continue;
                d = Math.min(d, reach * 0.99f);  // (inside its shape: it counts, nearer its middle first)
            }
            if (d <= reach && d / reach < bestD) {
                best = c;
                bestD = d / reach;
            }
        }
        return editing && hud != null ? hud : best != null ? best : hud;
    }

    private static boolean isButton(Ctl c) {
        return c != null && c != Ctl.LSTICK && c != Ctl.RSTICK && c != Ctl.MENU && c != Ctl.MOD
                && c != Ctl.AUTO_ZR && c != Ctl.DPAD_TOGGLE && c != Ctl.PALAMUTE && c != Ctl.AUTO_RUN_R && !c.hud();
    }

    // ---- los dedos ----------------------------------------------------------------------------------------------------

    private Finger finger(int id) {
        for (Finger f : fingers) if (f.id == id) return f;
        return null;
    }
    private Finger free() {
        for (Finger f : fingers) if (f.id < 0) return f;
        return null;
    }
    static int tapSerial;
    private int mapReply;
    private final Paint mapPaint=new Paint(Paint.ANTI_ALIAS_FLAG);
    private float mapX(){return Math.max(.0573f*getWidth(),getHeight()*.052f);}
    private boolean mapButton(float x,float y){
        return Math.hypot(x-mapX(),y-getHeight()*.112f)<getHeight()*.052f;
    }
    private void drawMapButton(Canvas c,int alpha){
        float h=getHeight(),r=h*.043f,x=mapX(),y=h*.112f;
        Paint p=mapPaint;
        p.setStyle(Paint.Style.FILL);
        p.setColor(mapReply<0?0xdd8e3024:mapReply==2?0xdd12553a:0xc2441417);
        c.drawCircle(x,y,r,p);
        p.setStyle(Paint.Style.STROKE);
        p.setStrokeWidth(r*.085f);
        p.setColor(mapReply==2?0xff84efaa:0xffdbb873);
        c.drawCircle(x,y,r,p);
        p.setStyle(Paint.Style.FILL);
        p.setTextSize(r*.72f);
        p.setTextAlign(Paint.Align.CENTER);
        String label=mapReply<0?"!":mapReply==0&&tapSerial!=0?"…":(tapSerial&1)==1?"局部":"全图";
        c.drawText(label,x,y-(p.ascent()+p.descent())/2,p);
    }
    private boolean onMap(float x,float y) {
        float h=getHeight();
        if(h<=0)return false;
        float u=(x-getWidth()*.5f)*1080f/h+960f, v=y*1080f/h;
        return u>=8 && u<=403 && v>=6 && v<=465;
    }
    private void checkReply(int ticket,int attempt){
        if(ticket!=tapSerial)return;
        try{
            java.io.File ack=new java.io.File(getContext().getFilesDir(),"reframework/data/ab62_ack614.txt");
            String msg=new String(java.nio.file.Files.readAllBytes(ack.toPath()),java.nio.charset.StandardCharsets.US_ASCII);
            if(msg.equals(ticket+":MATCH"))mapReply=2;
            else if(msg.equals(ticket+":OK"))mapReply=1;
        }catch(java.io.IOException ignored){}
        if(mapReply!=2 && attempt<10)postDelayed(()->checkReply(ticket,attempt+1),220);
        else if(mapReply==0)mapReply=-1;
        invalidate();
    }
    private void sendMapTap(){
        java.io.File dir=new java.io.File(getContext().getFilesDir(),"reframework/data");
        try{
            java.io.File tmp=new java.io.File(dir,"ab62_tap614.tmp");
            java.nio.file.Files.write(tmp.toPath(),Integer.toString(tapSerial+1).getBytes(java.nio.charset.StandardCharsets.US_ASCII));
            if(!tmp.renameTo(new java.io.File(dir,"ab62_tap614.json")))throw new java.io.IOException();
            final int ticket=++tapSerial;
            mapReply=0;
            postDelayed(()->checkReply(ticket,0),160);
        }catch(java.io.IOException ex){mapReply=-1;}
        invalidate();
    }
    private boolean hudTaken() {
        for (Finger f : fingers) if (f.id >= 0 && (f.hud || f.camera)) return true;
        return false;
    }

    private float contentLeft, contentTop, contentRight, contentBottom;
    private float surfaceLeft, surfaceTop, surfaceWidth, surfaceHeight;
    private float radialLeft, radialTop, radialRight, radialBottom;
    private int contentWidth, contentHeight;
    private long contentChecked = -1000;
    private final int[] gameLocation = new int[2], padLocation = new int[2];

    private void refreshContent() {
        long now = SystemClock.uptimeMillis();
        int w = getWidth(), h = getHeight();
        if (w == contentWidth && h == contentHeight && now - contentChecked < 1000) return;
        contentChecked = now;
        contentWidth = w; contentHeight = h;
        float aspect = 16f / 9f;
        int left = 0, top = 0;
        try {
            if (getContext() instanceof GameActivity) {
                GameActivity game = (GameActivity) getContext();
                android.view.View surface = game.findViewById(android.R.id.content);
                if (surface != null && surface.getWidth() > 0 && surface.getHeight() > 0) {
                    surface.getLocationOnScreen(gameLocation);
                    getLocationOnScreen(padLocation);
                    left = gameLocation[0] - padLocation[0];
                    top = gameLocation[1] - padLocation[1];
                    w = surface.getWidth(); h = surface.getHeight();
                }
                Ini ini = new Ini(SettingsMenu.gameFolder(game));
                if (ini.on("aspect_4_3")) aspect = 4f / 3f;
                else if (ini.on("aspect_16_10")) aspect = 16f / 10f;
                else if (ini.on("aspect_21_9")) aspect = 21f / 9f;
                else if (ini.on("aspect_stretch")) aspect = 0;
            }
        } catch (RuntimeException ignored) { }
        surfaceLeft = left; surfaceTop = top; surfaceWidth = w; surfaceHeight = h;
        float[] viewport = RiseMapLayout.viewport(w, h, aspect, left, top);
        contentLeft = viewport[0]; contentTop = viewport[1];
        contentRight = viewport[2]; contentBottom = viewport[3];
    }

    private void refreshRadialViewport() {
        if (surfaceWidth <= 0 || surfaceHeight <= 0 || !Float.isFinite(radialGeometry[5]) || radialGeometry[5] <= 0) {
            radialLeft = contentLeft; radialTop = contentTop; radialRight = contentRight; radialBottom = contentBottom;
            return;
        }
        float aspect = radialGeometry[5];
        int width = Math.round(surfaceWidth), height = Math.round(surfaceHeight);
        float shape = (float) width / height;
        if (shape > aspect + .01f) width = Math.max(1, Math.round(height * aspect));
        else if (shape < aspect - .01f) height = Math.max(1, Math.round(width / aspect));
        radialLeft = surfaceLeft + (Math.round(surfaceWidth) - width) / 2;
        radialTop = surfaceTop + (Math.round(surfaceHeight) - height) / 2;
        radialRight = radialLeft + width; radialBottom = radialTop + height;
    }
    private float radialX(float x) { return radialRight > radialLeft ? (x - radialLeft) / (radialRight - radialLeft) : Float.NaN; }
    private float radialY(float y) { return radialBottom > radialTop ? (y - radialTop) / (radialBottom - radialTop) : Float.NaN; }

    @SuppressLint("ClickableViewAccessibility")
    @Override
    public boolean onTouchEvent(MotionEvent e) {
        int action = e.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN && hiddenByPad() && cfg.touchOn) {
            revealed = true;
            invalidate();
        }
        if (action == MotionEvent.ACTION_CANCEL) { releaseAll(); return true; }
        int index = e.getActionIndex();
        long timeNs = e.getEventTime() * 1_000_000L;
        switch (action) {
            case MotionEvent.ACTION_DOWN:
            case MotionEvent.ACTION_POINTER_DOWN: {
                pollGameState();
                Finger f = free();
                if (f == null) break;
                f.id = e.getPointerId(index);
                f.x = f.x0 = e.getX(index);
                f.y = f.y0 = e.getY(index);
                f.down = e.getEventTime();
                f.moved = false;
                f.mask = 0;
                f.dirs = 0;
                f.hud = f.camera = f.radial = f.itemBar = false;
                f.buttonCameraCandidate = f.directButton = false;
                f.gesture.cancel();
                f.hud = false;
                f.mapKey=!editing && mapButton(f.x,f.y) && hit(f.x,f.y)==null;
                if(f.mapKey){f.modWindow=false; f.ctl=null; break;}
                f.modWindow = !editing && host.modTouch(MotionEvent.ACTION_DOWN, f.id,
                        e.getRawX(index), e.getRawY(index));
                if (f.modWindow) {
                    f.ctl = null;
                    break;
                }
                if (editing && toolbar(f.x, f.y)) {
                    f.ctl = null;
                    break;
                }
                f.ctl = null;
                f.itemBar = cfg.optional().itemBarTouchDown(f.id, f.x, f.y, e.getRawX(index), e.getRawY(index),
                        gameState, inputActive && !editing && cfg.touchOn, this, SystemClock.uptimeMillis());
                if (f.itemBar) break;
                if (!editing && cfg.touchOn && radialVisible) {
                    refreshContent();
                    refreshRadialViewport();
                    f.radial = cfg.optional().radialTouchDown(f.id, radialX(f.x), radialY(f.y), radialGeometry, f.down);
                    if (f.radial) { host.tick(); break; }
                }
                f.ctl = hit(f.x, f.y);
                if (!editing) {
                    if (f.ctl == null && !onMap(f.x,f.y) && active(Ctl.LSTICK)
                            && Math.abs(f.x-cx(Ctl.LSTICK)) < radius(Ctl.LSTICK)*2.05f
                            && Math.abs(f.y-cy(Ctl.LSTICK)) < radius(Ctl.LSTICK)*1.65f)
                        f.ctl = Ctl.LSTICK;
                    if (f.ctl == Ctl.LSTICK) {
                        if (leftOwner != null) { f.id = -1; break; }
                        unlocking = locked;
                        locked = false;
                        leftOwner = f;
                        invalidate();
                    } else if (f.ctl == Ctl.L && !cfg.hold[Ctl.L.ordinal()]) {
                        if (wheel != null) { f.id = -1; break; }
                        stopWheel();
                        removeCallbacks(cameraStop);
                        wheel = f;
                        cancelled = false;
                        sector = -1;
                        invalidate();
                        wheelOpen = true;
                        postDelayed(openWheel, 65);
                    }
                }
                if (!editing && cfg.touchOn && cfg.optional().controlsVisible()) {
                    Ctl tapped = cfg.optional().actionWheel.down(this, f.id, f.ctl, f.x, f.y);
                    if (tapped != null) {
                        f.directButton = true;
                        f.ctl = tapped;
                    }
                }
                boolean shortcutTouch = !editing && cfg.touchOn
                        && (gameState & (RiseGameState.HUNT_HUD | RiseGameState.MENU | RiseGameState.ITEM_POUCH)) == RiseGameState.HUNT_HUD
                        && f.ctl == null
                        && buttonHeld(Controls.L) && hudBox(Ctl.HUD_SHORTCUT).contains(f.x, f.y);
                if (!editing && f.ctl == null) {
                    refreshContent();
                    f.gesture.down(f.x, f.y, getWidth(), getHeight(), contentLeft, contentRight,
                            getResources().getDisplayMetrics().density, f.down, shortcutTouch);
                }
                if (f.ctl == null && !f.gesture.active() && floatingMode()
                        && floatingStick.down(f.id, f.x, f.y, getWidth(), getHeight(), radius(Ctl.LSTICK))) {
                    f.ctl = Ctl.LSTICK;
                    invalidate();
                }
                if (!editing && cfg.buttonCameraSwipe && f.ctl == null
                        && (!f.gesture.active() || f.gesture.cameraEligible()))
                    f.buttonCameraCandidate = buttonCameraSwipe.down(f.id, buttonHeld(), f.x, f.y, getHeight());
                if (editing) {
                    selected = f.ctl;
                    if (f.ctl != null) {
                        f.dx = cx(f.ctl) - f.x;
                        f.dy = cy(f.ctl) - f.y;
                    }
                } else if (f.ctl == null) {
                    if ((!f.gesture.active() || f.gesture.right()) && !hudTaken()) {
                        f.hud = true;
                        host.touchPoint(MotionEvent.ACTION_DOWN, f.x, f.y, timeNs, getWidth(), getHeight());
                    }
                } else {
                    press(f, true);
                    if ((cfg.buttonCameraSwipe || f.directButton) && f.ctl != Ctl.LSTICK && f.ctl != Ctl.RSTICK)
                        f.buttonCameraCandidate = buttonCameraSwipe.down(f.id, f.directButton || buttonHeld(), f.x, f.y, getHeight());
                }
                break;
            }
            case MotionEvent.ACTION_MOVE:
                for (int i = 0; i < e.getPointerCount(); i++) {
                    Finger f = finger(e.getPointerId(i));
                    if (f == null) continue;
                    if(f.mapKey){
                        if(!mapButton(e.getX(i),e.getY(i)))f.moved=true;
                        continue;
                    }
                    if (f.modWindow) {
                        host.modTouch(MotionEvent.ACTION_MOVE, f.id, e.getRawX(i), e.getRawY(i));
                        continue;
                    }
                    f.x = e.getX(i);
                    f.y = e.getY(i);
                    if (Math.hypot(f.x - f.x0, f.y - f.y0) > getHeight() * 0.025f) f.moved = true;
                    if (f.radial) {
                        // Keep a stationary icon press neutral until lift, even if another finger moves.
                        if (f.moved) cfg.optional().radialTouchMove(f.id, radialX(f.x), radialY(f.y));
                        continue;
                    }
                    if (f.itemBar) {
                        cfg.optional().itemBarTouchMove(f.id, f.x, f.y, SystemClock.uptimeMillis());
                        continue;
                    }
                    f.gesture.move(f.x, f.y);
                    if (editing) {
                        if (f.ctl != null) {
                            float[] p = cfg.place[f.ctl.ordinal()];
                            float px = f.x + f.dx, py = f.y + f.dy;
                            if (cfg.grid) {  // (the center on the grid's nearest crossing)
                                float g = gridStep();
                                px = Math.round(px / g) * g;
                                py = Math.round(py / g) * g;
                            }
                            if (f.ctl.hud()) {
                                refreshContent();
                                RiseHudEditor.move(f.ctl, px, py, contentLeft, contentTop, contentRight, contentBottom, p);
                            } else {
                                p[0] = clamp(px / getWidth(), 0.02f, 0.98f);
                                p[1] = clamp(py / getHeight(), 0.03f, 0.97f);
                            }
                        }
                    } else if (f == wheel) {
                        trackWheel(e,i,f);
                    } else if (f.camera) {
                        swipe(f, e.getEventTime());
                    } else if ((f.buttonCameraCandidate && (f.directButton || buttonHeld()) && buttonCameraSwipe.move(f.id, f.x, f.y))
                            || (f.ctl == null && cfg.cameraSwipe && f.gesture.cameraEligible() && f.gesture.moved()
                            && (gameState & (RiseGameState.MENU | RiseGameState.ITEM_POUCH)) == 0)) {
                        if (f.hud) host.touchPoint(MotionEvent.ACTION_CANCEL, f.x, f.y, timeNs, getWidth(), getHeight());
                        f.hud = false;
                        f.gesture.cancel();
                        if (startRadialSwipe(f, e.getEventTime())) continue;
                        f.camera = true;
                        f.lastX = f.x0;
                        f.lastY = f.y0;
                        f.lastT = f.down;
                        swipe(f, e.getEventTime());
                    } else if (f.hud) {
                        host.touchPoint(MotionEvent.ACTION_MOVE, f.x, f.y, timeNs, getWidth(), getHeight());
                    } else if (f.ctl != null && !f.directButton) {
                        move(f);
                    }
                }
                break;
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_POINTER_UP:
            case MotionEvent.ACTION_CANCEL: {
                boolean all = action == MotionEvent.ACTION_CANCEL;
                if (all) {
                    clearWire();
                    if (wheelOpen || wheel != null) stopWheel();
                    if (locked) { locked = false; lx = ly = 0; invalidate(); }
                }
                if (editing) host.layoutChanged();
                for (int i = 0; i < e.getPointerCount(); i++) {
                    if (!all && i != index) continue;
                    Finger f = finger(e.getPointerId(i));
                    if (f == null) continue;
                    if(f.mapKey){
                        if(!all && !editing && !f.moved && mapButton(e.getX(i),e.getY(i)))sendMapTap();
                        f.mapKey=false; f.id=-1; continue;
                    }
                    boolean mapClick=!all && !editing && !f.modWindow && !f.camera && !f.moved && f.ctl==null
                            && SystemClock.uptimeMillis()-f.down<=300 && onMap(f.x0,f.y0) && onMap(e.getX(i),e.getY(i))
                            && Math.hypot(e.getX(i)-f.x0,e.getY(i)-f.y0)<=getHeight()*.022f;
                    if (mapClick) sendMapTap();
                    if (f.modWindow) {
                        host.modTouch(all ? MotionEvent.ACTION_CANCEL : MotionEvent.ACTION_UP, f.id,
                                e.getRawX(i), e.getRawY(i));
                        f.modWindow = false;
                    } else if (f.radial) {
                        cfg.optional().radialTouchUp(f.id, radialX(e.getX(i)), radialY(e.getY(i)), SystemClock.uptimeMillis());
                        f.radial = false;
                    } else if (f.itemBar) {
                        cfg.optional().itemBarTouchUp(f.id, e.getX(i), e.getY(i), SystemClock.uptimeMillis(), all);
                        f.itemBar = false;
                    } else if (f.hud) {
                        long tap = f.gesture.up(e.getX(i), e.getY(i), SystemClock.uptimeMillis(), all, f.camera);
                        host.touchPoint(tap != 0 || all ? MotionEvent.ACTION_CANCEL : MotionEvent.ACTION_UP,
                                e.getX(i), e.getY(i), timeNs, getWidth(), getHeight());
                        if (tap != 0 && cfg.optional().screenGestureAEnabled(gameState)) {
                            tapInput.add(tap, SystemClock.uptimeMillis()); host.tick();
                        }
                    } else if (!editing && f.ctl != null) {
                        if (f.directButton) cfg.optional().actionWheel.up(f.id);
                        if (f == wheel) {
                            trackWheel(e,i,f);
                            invalidate();
                            wheel = null;
                            if (selecting) {
                                if (ready) queueCenter();
                            } else stopWheel();
                        }
                        if (!all && f == leftOwner) {
                            f.x=e.getX(i); f.y=e.getY(i);
                            stickTo(f);
                        }
                        release(f, !all);
                    } else if (f.gesture.active()) {
                        long tap = f.gesture.up(e.getX(i), e.getY(i), SystemClock.uptimeMillis(), all, f.camera);
                        if (tap != 0 && cfg.optional().screenGestureAEnabled(gameState)) {
                            tapInput.add(tap, SystemClock.uptimeMillis()); host.tick();
                        }
                    }
                    releaseButtonCamera(f);
                    f.gesture.cancel();
                    f.id = -1;
                    f.ctl = null;
                    f.hud = false;
                }
                if (all) cfg.optional().reset();
                break;
            }
            default:
                break;
        }
        update(action == MotionEvent.ACTION_MOVE);
        return true;
    }

    private static float clamp(float v, float lo, float hi) { return Math.max(lo, Math.min(hi, v)); }

    private void releaseButtonCamera(Finger f) {
        if (f.camera) {
            removeCallbacks(cameraStop);
            rx = ry = 0;
            f.camera = false;
        }
        f.cameraAxes = 0;
        boolean cameraStillHeld = false;
        for (Finger other : fingers)
            if (other.id >= 0 && other.camera) { cameraStillHeld = true; break; }
        if (!cameraStillHeld) host.cameraSwipe(0, 0, false);
        buttonCameraSwipe.up(f.id);
        f.buttonCameraCandidate = false;
    }

    private boolean startRadialSwipe(Finger f, long now) {
        if (f.ctl != null || !cfg.touchOn || !buttonHeld(Controls.L) || pressed(Ctl.RSTICK)
                || cfg.optional().radialTouchActive()) return false;
        if (!radialVisible) pollRadialGeometry(); // L can open the ring between DOWN and the first drag.
        if (!radialVisible) return false;
        // Anchor the ring at the blank touch once. Never replay an existing camera drag when L appears.
        float[] ring = radialGeometry.clone();
        ring[0] = radialX(f.x0);
        ring[1] = radialY(f.y0);
        if (!cfg.optional().radialTouchDown(f.id, ring[0], ring[1], ring, now)) return false;
        releaseButtonCamera(f);
        f.radial = true;
        cfg.optional().radialTouchMove(f.id, radialX(f.x), radialY(f.y));
        return true;
    }

    // Keep the legacy smoothed stick per unlearned axis; a learned player-camera axis consumes normalized distance.
    private void swipe(Finger f, long timeMs) {
        float height = getHeight();
        if (height <= 0) { f.cameraAxes = 0; return; }
        float mx = f.x - f.lastX, my = f.y - f.lastY;
        float speed = cfg.swipeSpeed / 100f;
        // Both host calls use up-positive Y. The stick path converts its screen Y in update().
        f.cameraAxes = host.cameraSwipe(mx / height * speed, -my / height * speed, directCameraAllowed()) & 3;
        float dt = Math.max(timeMs - f.lastT, 4) / 1000f;
        float gain = 2.0f * speed / height;
        float vx = clamp(mx / dt * gain, -1, 1), vy = clamp(my / dt * gain, -1, 1);
        if ((f.cameraAxes & 1) == 0) rx = rx * 0.4f + vx * 0.6f; else rx = 0;
        if (vy * ry < 0) ry = 0;  // Don't smooth a reversal through the old pitch direction.
        if ((f.cameraAxes & 2) == 0) ry = ry * 0.4f + vy * 0.6f; else ry = 0;
        f.lastX = f.x;
        f.lastY = f.y;
        f.lastT = timeMs;
        removeCallbacks(cameraStop);
        postDelayed(cameraStop, 70);
    }

    private boolean directCameraAllowed() {
        return directCameraAllowed(buttonHeld(Controls.L), pressed(Ctl.RSTICK));
    }

    private boolean directCameraAllowed(boolean lHeld, boolean manualRight) {
        return !editing && !lHeld && !manualRight && !radialVisible && !cfg.optional().radialTouchActive()
                && (gameState & (RiseGameState.MENU | RiseGameState.ITEM_POUCH | RiseGameState.LOADING)) == 0
                && (gameState & (RiseGameState.HUNT_HUD | RiseGameState.VILLAGE)) != 0;
    }

    // A second finger can tap a combo without adding the held main key to its mask.
    void releasePrimary(Ctl primary) {
        latched[primary.ordinal()] = false;
        for (Finger f : fingers) if (f.id >= 0 && f.ctl == primary) f.mask = 0;
    }

    private Finger leftOwner, wheel;
    private boolean sprint, selecting, wheelOpen, ready;
    private float wx, wy;
    private boolean locked, armed, unlocking, cancelled;
    private int sector = -1;
    private boolean committing() { return wheelOpen && wheel == null && selecting && ready; }
    // Both the outer ring and the native eight-slot HUD use this radius.
    private float ringRadius() {
        return ShortcutGeometry.radius(getHeight(), cfg.cancelRadius, unit(), scale(Ctl.L));
    }

    private String sentGeometry;
    private final Runnable sendGeometry = () -> writeGeometry();
    void syncShortcuts() {
        removeCallbacks(sendGeometry);
        postDelayed(sendGeometry, 32);
    }
    private void writeGeometry() {
        if (getWidth() <= 0 || getHeight() <= 0 || !(getContext() instanceof GameActivity)) return;
        java.io.File folder=SettingsMenu.gameFolder((GameActivity)getContext());
        if (folder==null) return;
        Ini ini=new Ini(folder);
        float ratio=ini.on("aspect_4_3") ? 4f/3 : ini.on("aspect_16_10") ? 1.6f :
                ini.on("aspect_21_9") ? 21f/9 : ini.on("aspect_stretch") ? (float)getWidth()/getHeight() : 16f/9;
        String value=ShortcutGeometry.encode(getWidth(),getHeight(),ratio,
            cx(Ctl.L),cy(Ctl.L),ringRadius(),cx(Ctl.DPAD),cy(Ctl.DPAD),radius(Ctl.DPAD));
        if(value.equals(sentGeometry)) return;
        java.io.File dir=new java.io.File(getContext().getFilesDir(),"reframework/data");
        try {
            java.nio.file.Files.createDirectories(dir.toPath());
            java.io.File tmp=new java.io.File(dir,"shortcut_geometry.tmp");
            java.nio.file.Files.write(tmp.toPath(),value.getBytes(java.nio.charset.StandardCharsets.US_ASCII));
            java.nio.file.Files.move(tmp.toPath(),new java.io.File(dir,"shortcut_geometry.txt").toPath(),
                    java.nio.file.StandardCopyOption.REPLACE_EXISTING,java.nio.file.StandardCopyOption.ATOMIC_MOVE);
            sentGeometry=value;
        } catch(java.io.IOException ex) { android.util.Log.w("Touch","Shortcut geometry",ex); }
    }

    private final Runnable openWheel = () -> {
        ready = true;

        update();
        if (wheel == null && selecting) queueCenter();
    };
    private void queueCenter() {
        postDelayed(centerWheel, 80);
    }
    private final Runnable closeWheel = () -> { stopWheel(); update(); };
    private final Runnable centerWheel = () -> {
        selecting = false;
        update();
        postDelayed(closeWheel, 95);
    };

    private void stopWheel() {
        removeCallbacks(openWheel);
        removeCallbacks(centerWheel);
        removeCallbacks(closeWheel);
        wheel = null;
        wheelOpen = ready = selecting = false;
        sector = -1;
        invalidate();
        wx = wy = rx = ry = 0;
    }

    private void trackWheel(MotionEvent e,int i,Finger f) {
        for (int h=0; h<e.getHistorySize() && !cancelled; h++)
            aim(e.getHistoricalX(i,h), e.getHistoricalY(i,h),f);
        aim(e.getX(i),e.getY(i),f);
    }

    // Only the preview changes before lift. A live tilt followed by neutral uses a Type 1 item.
    private void aim(float px,float py,Finger f) {
        if (cancelled) return;
        if (Math.hypot(px-cx(Ctl.L),py-cy(Ctl.L)) > ringRadius()) {
            cancelled = true;
            f.mask = 0;
            removeCallbacks(openWheel);
            selecting = ready = false;
            sector = -1;
            wx = wy = 0;
            invalidate();
            return;
        }
        float dx=px-f.x0, dy=py-f.y0;
        float d=(float)Math.hypot(dx,dy);
        if (d < Math.min(getHeight() * (selecting ? .042f : .066f),ringRadius()*.30f)) return;
        // The target dots are centered on L, even when the thumb landed off-center.
        dx=px-cx(Ctl.L); dy=py-cy(Ctl.L);
        d=(float)Math.hypot(dx,dy);
        if (d < ringRadius()*.16f) return;
        double step=Math.PI/4, angle=Math.atan2(dy,dx);
        int next=(int)Math.round(angle/step) & 7;
        if (next == sector || (selecting && (wx*dx+wy*dy)/d > Math.cos(step*.57))) return;
        sector=next;
        selecting=true;
        wx=(float)Math.cos(step*sector);
        wy=(float)Math.sin(step*sector);
        host.tick();
        invalidate();
    }

    // The sequence outlives short taps. Never keep a released pointer as its owner.
    private Finger wireOwner;
    private long wireMask, wireChord;
    private boolean wireCanRelease;
    private final Runnable wireEnd = () -> { clearWire(); update(); };
    private void finishWire() {
        wireMask = Controls.ZL;
        postDelayed(wireEnd, 45);
    }
    private final Runnable wireMinimum = () -> {
        wireCanRelease = true;
        if (wireOwner == null) { finishWire(); update(); }
    };
    private final Runnable wireAction = () -> {
        wireMask = wireChord;
        postDelayed(wireMinimum, 100);
        update();
    };
    private void clearWire() {
        removeCallbacks(wireAction);
        removeCallbacks(wireMinimum);
        removeCallbacks(wireEnd);
        wireOwner = null;
        wireCanRelease = false;
        wireMask = wireChord = 0;
    }
    private void beginWire(Finger f) {
        clearWire();
        wireOwner = f;
        wireChord = f.mask;
        f.mask = 0;
        wireMask = Controls.ZL;
        postDelayed(wireAction, cfg.wireLead);
    }
    private boolean wireCombo(long mask) {
        return mask == (Controls.ZL | Controls.A) || mask == (Controls.ZL | Controls.X)
                || mask == (Controls.ZL | Controls.B);
    }

    private void press(Finger f, boolean first) {
        Ctl c = f.ctl;
        if (Controls.isStick(c)) return;
        if (c == Ctl.DPAD) {
            int was = f.dirs;
            f.dirs = dpadDirs(f);
            f.mask = dirMask(f.dirs);
            if (f.dirs != 0 && f.dirs != was) host.tick();
            return;
        }
        if (c == Ctl.PALAMUTE) {
            if (first) host.tick();
            return;
        }
        if (c == Ctl.MENU || c == Ctl.MOD || c == Ctl.AUTO_ZR || c == Ctl.DPAD_TOGGLE || c == Ctl.AUTO_RUN_R) return;
        if (cfg.hold[c.ordinal()] && !cfg.onWheel(c)) {  // (tap to hold: each new touch flips it; the finger itself presses nothing)
            f.mask = 0;
            if (first) {
                latched[c.ordinal()] = !latched[c.ordinal()];
                host.tick();
            }
            return;
        }
        f.mask = cfg.buttons(c);
        if (first && c.combo() && cfg.wireLead > 0 && wireCombo(f.mask)) beginWire(f);
        if (first || f.mask != 0) host.tick();
    }

    private void move(Finger f) {
        Ctl c = f.ctl;
        if (Controls.isStick(c)) return;
        if (c == Ctl.DPAD) {
            Ctl under = cfg.slide ? hit(f.x, f.y) : Ctl.DPAD;
            if (under == Ctl.DPAD || under == null || !isButton(under)) {
                press(f, false);
                return;
            }
        }
        if (!cfg.slide) return;
        Ctl under = hit(f.x, f.y);
        if (under != null && under != c && isButton(under)) {  // (al pasar a otro botón: suelta este y pulsa aquel)
            if (f == wireOwner) clearWire();
            f.ctl = under;
            f.dirs = 0;
            press(f, true);
        }
    }

    private void release(Finger f, boolean lifted) {
        if (f == wireOwner) {
            wireOwner = null;
            if (!lifted) clearWire();
            else if (wireCanRelease) finishWire();
        }
        Ctl c = f.ctl;
        if (c == Ctl.DPAD_TOGGLE && lifted && !f.moved) {
            RiseDpadToggle.toggle(cfg);
            if (!cfg.shown[Ctl.DPAD.ordinal()]) {
                for (Finger other : fingers) if (other.ctl == Ctl.DPAD) {
                    other.id = -1; other.ctl = null; other.mask = 0; other.dirs = 0;
                }
                latched[Ctl.DPAD.ordinal()] = false;
            }
            host.tick();
            invalidate();
        }
        if (c == Ctl.AUTO_ZR && lifted && !f.moved) {
            RiseAutoZrSwitch.toggle(cfg);
            host.tick();
            invalidate();
        }
        if (c == Ctl.AUTO_RUN_R && lifted && !f.moved && cfg.optional().toggleAutoRun()) {
            host.tick();
            invalidate();
        }
        if (c == Ctl.MENU && lifted && !f.moved) host.openMenu();
        if (c == Ctl.MOD && lifted && !f.moved) {
            host.tick();
            host.toggleModUi();
        }
        if ((c == Ctl.LSTICK || c == Ctl.RSTICK) && lifted && cfg.stickPress && !(c == Ctl.LSTICK && (unlocking || f.moved))) {
            // un toque corto sin mover el stick: L3 / R3
            long held = SystemClock.uptimeMillis() - f.down;
            if (held < 250 && Math.hypot(f.x - f.x0, f.y - f.y0) < radius(c) * 0.18f) {
                final long bit = c == Ctl.LSTICK ? Controls.LSTICK : Controls.RSTICK;
                pulse |= bit;
                host.tick();
                postDelayed(() -> {
                    pulse &= ~bit;
                    update();
                }, 90);
            }
        }
        if (c == Ctl.LSTICK) {
            locked = lifted && armed;
            lx = 0;
            ly = locked ? -1 : 0;
            armed = unlocking = false;
            leftOwner = null;
            sprint = false;
            if (floatingStick.owns(f.id)) { floatingStick.up(f.id); }
            invalidate();
        }
        if (c == Ctl.RSTICK) rx = ry = 0;
        f.mask = 0;
        f.dirs = 0;
    }

    // El stick sigue al dedo desde su centro; fuera del aro, al tope en esa dirección. La zona muerta del menú, radial.
    private void stickTo(Finger f) {
        Ctl c = f.ctl;
        float r = radius(c) * 0.8f;
        float x = (f.x - (f == leftOwner ? f.x0 : cx(c))) / r;
        float y = (f.y - (f == leftOwner ? f.y0 : cy(c))) / r;
        if (f == leftOwner) {
            float travel = -y*.8f, threshold=cfg.sprintDistance/100f;
            boolean next = sprint ? travel >= threshold*.68f && Math.abs(x) < -y*1.75f
                                  : travel >= threshold && Math.abs(x) < -y*.80f;
            boolean lock = cfg.runLock && next && travel >= threshold + .5f && Math.abs(x) < -y*.40f;
            if (armed != lock) { armed = lock; invalidate(); }
            if (next != sprint) {
                sprint = next;
                if (next) host.tick();
                invalidate();
            }
            f.mask = sprint ? Controls.R : 0;
        }
        float m = (float) Math.hypot(x, y);
        if (m > 1) {
            x /= m;
            y /= m;
            m = 1;
        }
        float zone = cfg.touchDeadzone / 100f;
        if (m <= zone) {
            x = y = 0;
        } else {
            float k = (m - zone) / (1 - zone) / m;
            x *= k;
            y *= k;
        }
        if (c == Ctl.LSTICK) {
            lx = x;
            ly = y;
        } else {
            rx = x;
            ry = y;
        }
    }

    // La cruceta en ocho sectores: arriba, abajo, izquierda, derecha y las diagonales (dos brazos a la vez)
    private int dpadDirs(Finger f) {
        float dx = f.x - cx(Ctl.DPAD), dy = f.y - cy(Ctl.DPAD);
        if (Math.hypot(dx, dy) < radius(Ctl.DPAD) * 0.22f) return 0;
        double a = Math.toDegrees(Math.atan2(dy, dx));  // 0 a la derecha, 90 abajo
        int sector = (int) Math.floor(((a + 360 + 22.5) % 360) / 45);
        switch (sector) {
            case 0: return 8;       // derecha
            case 1: return 8 | 2;   // abajo a la derecha
            case 2: return 2;       // abajo
            case 3: return 4 | 2;
            case 4: return 4;       // izquierda
            case 5: return 4 | 1;
            case 6: return 1;       // arriba
            default: return 8 | 1;
        }
    }
    private boolean buttonHeld() {
        return buttonHeld(~0L);
    }
    private boolean buttonHeld(long buttons) {
        for (Finger f : fingers)
            if (f.id >= 0 && f.ctl != null && (cfg.optional().controlButtons(f.ctl, gameState, f.mask) & buttons) != 0) return true;
        for (Ctl c : CONTROLS)
            if (latched[c.ordinal()] && cfg.hold[c.ordinal()] && (cfg.optional().controlButtons(c, gameState, cfg.buttons(c)) & buttons) != 0) return true;
        return false;
    }
    private static long dirMask(int dirs) {
        long m = 0;
        if ((dirs & 1) != 0) m |= Controls.UP;
        if ((dirs & 2) != 0) m |= Controls.DOWN;
        if ((dirs & 4) != 0) m |= Controls.LEFT;
        if ((dirs & 8) != 0) m |= Controls.RIGHT;
        return m;
    }

    // Lo que tocan los dedos, al loader (solo si cambió)
    private void update() {
        update(false);
    }

    void refreshItemBarTouchInput() { update(); }

    private void update(boolean moving) {
        publishHudLayout();
        long now = SystemClock.uptimeMillis();
        cfg.optional().radialTouchUpdate(now, inputActive && !editing && radialVisible);
        long buttons = pulse | cfg.optional().itemBarTouchButtons(now) | wireMask;
        if (tapInput.active()) {
            if (cfg.optional().screenGestureAEnabled(gameState)) buttons |= tapInput.buttons(now);
            else tapInput.cancel();
        }
        long interaction = 0;
        boolean rideHeld = false;
        if (!editing)
            for (Ctl c : CONTROLS)
                if (latched[c.ordinal()] && cfg.hold[c.ordinal()] && active(c)) {
                    if (c == Ctl.A) interaction |= Controls.A;
                    else buttons |= cfg.optional().controlButtons(c, gameState, cfg.buttons(c));
                }
        int on = 0;
        for (Finger f : fingers) {
            if (f.id < 0 || editing) continue;
            if (f.ctl == Ctl.PALAMUTE) rideHeld = true;
            if (f.ctl == Ctl.A) {
                interaction |= f.mask & Controls.A;
                buttons |= f.mask & ~Controls.A;
            } else buttons |= cfg.optional().controlButtons(f.ctl, gameState, f.mask);
            long gesture = f.gesture.buttons(now);
            if ((gesture & Controls.A) != 0 && cfg.optional().screenGestureAEnabled(gameState)) interaction |= Controls.A;
            buttons |= gesture & ~Controls.A;
            if (Controls.isStick(f.ctl)) {
                // Merge manual input after every swipe and its delayed return to center.
                stickTo(f);
                on |= f.ctl == Ctl.LSTICK ? 1 : 2;
            }
        }
        int cameraAxes = 0;
        boolean directAllowed = directCameraAllowed((buttons & Controls.L) != 0, (on & 2) != 0);
        for (Finger f : fingers) {
            if (f.id >= 0 && f.camera && !editing) {
                on |= 2;
                f.cameraAxes = host.cameraSwipe(0, 0, directAllowed) & 3;
                cameraAxes |= f.cameraAxes;
            }
        }
        buttons |= cfg.optional().interactionButtons(interaction, gameState, now);
        buttons |= cfg.optional().rideButtons(inputActive && !editing && rideHeld, gameState);
        if (on == 0 && (rx != 0 || ry != 0)) on |= 2;  // (the last swipe's stick going back to the middle)
        if (locked && !editing) { buttons |= Controls.R; on |= 1; }
        if (wheelOpen) {
            if (!cancelled) buttons |= Controls.L;
            on |= 2;
        }
        sticksOn = on;
        float rightX = rx, rightY = ry;
        if (cfg.optional().radialTouchActive()) {
            cameraAxes = 0;
            buttons |= cfg.optional().radialTouchButtons();
            on |= 2;
            rightX = cfg.optional().radialTouchX(); rightY = cfg.optional().radialTouchY();
        }
        if (wheelOpen) { rightX = committing() ? wx : 0; rightY = committing() ? -wy : 0; }
        if ((cameraAxes & 1) != 0) rightX = 0;
        if ((cameraAxes & 2) != 0) rightY = 0;
        long stickAssist = cfg.optional().stickButtons(inputActive && !editing, gameState, (on & 1) != 0, lx, ly, buttons);
        buttons |= stickAssist;
        long manualButtons = buttons;
        buttons |= autoZr.buttons(inputActive && !editing && stickAssist == 0 && cfg.autoZr && !cfg.optional().replacesAutoZr(),
                (gameState & RiseGameState.CAN_RUN) != 0, (on & 1) != 0, lx, ly, buttons);
        buttons |= cfg.optional().runButtons(inputActive && !editing && stickAssist == 0, gameState, (on & 1) != 0, lx, ly, manualButtons);
        if (output.changed(buttons, on, lx, ly, rightX, rightY)) {
            host.send(buttons, on, cameraAxes, lx, -ly, rightX, -rightY);  // (al juego, hacia arriba positivo)
        }
        removeCallbacks(assistPoll);
        if (inputActive && isAttachedToWindow())
            postDelayed(assistPoll, RiseTouchOutput.pollDelay(tapInput.active() || cfg.optional().radialTouchActive() || cfg.optional().itemBarTouchActive(),
                    buttons != 0 || on != 0 || hudTaken()));
        if (editing) invalidate();
        else if (moving && (animateControls || floatingMode())) {
            if (!animationFramePending) {
                animationFramePending = true;
                Choreographer.getInstance().postFrameCallback(animationFrame);
            }
        } else if ((animateControls || floatingMode()) && syncAppearance(isHardwareAccelerated() ? null : damage)) {
            if (isHardwareAccelerated()) super.invalidate();
            else super.invalidate(damage);
        }
    }

    private void drawAnimatedControls(long frameTime) {
        if (frameTime + 500_000L < nextAnimationFrame) {
            Choreographer.getInstance().postFrameCallback(animationFrame);
            return;
        }
        animationFramePending = false;
        nextAnimationFrame = frameTime >= nextAnimationFrame + animationFrameNs
                ? frameTime + animationFrameNs : nextAnimationFrame + animationFrameNs;
        if (editing) return;
        if (isHardwareAccelerated()) {
            if (syncAppearance(null)) super.invalidate();
        } else if (syncAppearance(damage)) super.invalidate(damage);
    }

    private boolean syncAppearance(Rect changedArea) {
        boolean changed = false;
        if (changedArea != null) changedArea.setEmpty();
        for (Ctl ctl : CONTROLS) {
            if (!active(ctl)) continue;
            boolean live = !editing && (animateControls || (ctl == Ctl.LSTICK && floatingMode()));
            int k = ctl.ordinal();
            boolean left = ctl == Ctl.LSTICK, right = ctl == Ctl.RSTICK;
            long clickBit = left || ctl == Ctl.L3 ? Controls.LSTICK : right || ctl == Ctl.R3 ? Controls.RSTICK : 0;
            boolean down = live && !left && !right && ctl != Ctl.DPAD &&
                    (pressed(ctl) || (latched[k] && cfg.hold[k]));
            down |= !editing && ((ctl == Ctl.AUTO_ZR && cfg.autoZr)
                    || (ctl == Ctl.AUTO_RUN_R && cfg.optional().autoRunState() == 1)
                    || (ctl == Ctl.DPAD_TOGGLE && cfg.shown[Ctl.DPAD.ordinal()]));
            boolean held = live && ((left && (sticksOn & 1) != 0) || (right && (sticksOn & 2) != 0));
            int dirs = live && ctl == Ctl.DPAD ? dpadHeld() : 0;
            float x = live && left ? lx : live && right ? rx : 0;
            float y = live && left ? ly : live && right ? ry : 0;
            if (artwork[k].set(down, held, live && (pulse & clickBit) != 0, dirs, x, y)) {
                dirtyGlyphs |= 1L << k;
                changed = true;
                if (changedArea != null) {
                    // Custom text and combo names can extend past the button plate.
                    if (left && leftOwner != null) {
                        int reach = (int)(radius(ctl)*1.55f)+3;
                        int px = (int)leftOwner.x0, py = (int)leftOwner.y0;
                        changedArea.union(px-reach,py-reach,px+reach,py+reach);
                    } else if (cfg.label[k] != null || ctl.combo()) changedArea.set(0, 0, getWidth(), getHeight());
                    else {
                        // Includes the stick knob at full travel, its widest outline and antialiasing.
                        float extent = 1.25f * radius(ctl) + 2;
                        changedArea.union((int) Math.floor(cx(ctl) - extent), (int) Math.floor(cy(ctl) - extent),
                                (int) Math.ceil(cx(ctl) + extent), (int) Math.ceil(cy(ctl) + extent));
                    }
                }
            }
        }
        return changed;
    }

    @Override public void invalidate() {
        dirtyGlyphs = -1L;
        super.invalidate();
    }

    @Override protected void onSizeChanged(int w, int h, int oldW, int oldH) {
        super.onSizeChanged(w, h, oldW, oldH);
        publishHudLayout();
        syncShortcuts();
        dirtyGlyphs = -1L;
    }

    @Override protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        if (inputActive) post(assistPoll);
    }

    @Override protected void onDetachedFromWindow() {
        inputActive = false;
        releaseAll();
        removeCallbacks(assistPoll);
        Choreographer.getInstance().removeFrameCallback(animationFrame);
        animationFramePending = false;
        nextAnimationFrame = 0;
        for (Appearance a : artwork) if (a.node != null) a.node.discardDisplayList();
        dirtyGlyphs = -1L;
        removeCallbacks(sendGeometry);
        super.onDetachedFromWindow();
    }

    // Suelta todo (al abrir el menú o al irse la app a segundo plano)
    void releaseAll() {
        host.cameraSwipe(0, 0, false);
        clearWire();
        if (wheelOpen) stopWheel();
        if (leftOwner != null || locked) invalidate();
        locked = armed = unlocking = false;
        leftOwner = null;
        sprint = false;
        for (Finger f : fingers) {
            if (f.modWindow) {
                host.modTouch(MotionEvent.ACTION_CANCEL, f.id, 0, 0);
                f.modWindow = false;
            }
            if (f.hud) host.touchPoint(MotionEvent.ACTION_CANCEL, f.x, f.y, SystemClock.uptimeMillis() * 1_000_000L, getWidth(),
                    getHeight());
            f.id = -1;
            f.ctl = null;
            f.hud = false;
            f.radial = false;
            f.itemBar = false;
            f.camera = false;
            f.cameraAxes = 0;
            f.buttonCameraCandidate = false;
            f.gesture.cancel();
            f.mask = 0;
        }
        removeCallbacks(cameraStop);
        buttonCameraSwipe.cancel();
        tapInput.cancel();
        cfg.optional().radialTouchCancel();
        autoZr.reset();
        cfg.optional().reset();
        floatingStick.cancel();
        pulse = 0;
        java.util.Arrays.fill(latched, false);
        lx = ly = rx = ry = 0;
        update();
        invalidate();
    }

    // ---- la barra del modo edición ------------------------------------------------------------------------------------

    private static final int BAR_SMALLER = 0, BAR_BIGGER = 1, BAR_EDIT = 2, BAR_ADD = 3, BAR_DELETE = 4, BAR_HIDE = 5,
            BAR_GRID = 6, BAR_RESET = 7, BAR_DONE = 8, BAR_ITEMS = 9;

    // The grid's step: a fortieth of the screen's height
    private float gridStep() { return getHeight() / 40f; }

    private boolean barVisible(int i) {
        if (cfg.optional().hudAdjustmentEditing()) return i == BAR_GRID || i == BAR_RESET || i == BAR_DONE;
        return true;
    }

    private RectF barItem(int i) {
        float h = getHeight() * 0.085f, w = getHeight() * 0.17f, gap = h * 0.3f;
        int count = 0, index = 0;
        for (int item = 0; item < BAR_ITEMS; item++) {
            if (!barVisible(item)) continue;
            if (item == i) index = count;
            count++;
        }
        float total = count * w + (count - 1) * gap;
        float x = (getWidth() - total) / 2 + index * (w + gap), y = getHeight() * 0.18f;
        return new RectF(x, y, x + w, y + h);
    }
    private String barLabel(int i) {
        switch (i) {
            case BAR_SMALLER: return "−";
            case BAR_BIGGER: return "+";
            case BAR_EDIT: return "Edit";
            case BAR_ADD: return "Add";
            case BAR_DELETE: return "Delete";
            case BAR_HIDE: return selected != null && !cfg.shown[selected.ordinal()] ? "Show" : "Hide";
            case BAR_GRID: return cfg.grid ? "Grid ✓" : "Grid";
            case BAR_RESET: return "Reset";
            default: return "Done";
        }
    }

    // Un toque en la barra: true si era suyo
    private boolean toolbar(float x, float y) {
        for (int i = 0; i < BAR_ITEMS; i++) {
            if (!barVisible(i)) continue;
            if (!barItem(i).contains(x, y)) continue;
            switch (i) {
                case BAR_SMALLER:
                case BAR_BIGGER:
                    if (selected != null && !selected.hud()) {
                        float[] p = cfg.place[selected.ordinal()];
                        p[2] = clamp(p[2] + (i == BAR_BIGGER ? 0.1f : -0.1f), 0.5f, 2.5f);
                    }
                    break;
                case BAR_EDIT:
                    if (selected != null && !selected.hud()) host.editControl(selected);
                    else if (selected != null) hint = "Drag this HUD area to move it; Reset restores its game position.";
                    break;
                case BAR_ADD: {
                    int k = cfg.freeCombo();
                    if (k < 0) {
                        hint = "No free button slot. Check Settings → Combos.";
                        break;
                    }
                    Ctl c = Ctl.values()[Ctl.COMBO1.ordinal() + k];
                    float[] p = cfg.place[c.ordinal()];
                    p[0] = 0.5f;
                    p[1] = 0.5f;
                    p[2] = 1;
                    cfg.shown[c.ordinal()] = true;
                    selected = c;
                    host.addButton(k);
                    break;
                }
                case BAR_DELETE:
                    if (selected == null) {
                        hint = "Tap a button you added, then Delete.";
                    } else if (!selected.combo()) {
                        hint = "Only buttons you added can be deleted: Hide takes this one off the screen.";
                    } else {
                        cfg.removeButton(selected.comboIndex());
                        selected = null;
                        host.buttonRemoved();
                    }
                    break;
                case BAR_HIDE:
                    if (selected != null && selected != Ctl.MENU && !selected.hud()) cfg.shown[selected.ordinal()] = !cfg.shown[selected.ordinal()];
                    break;
                case BAR_GRID:
                    cfg.grid = !cfg.grid;
                    break;
                case BAR_RESET:
                    if (cfg.optional().hudAdjustmentEditing()) cfg.optional().resetHudLayout(cfg.place);
                    else cfg.resetLayout();
                    break;
                default:
                    cfg.optional().hudAdjustmentEditing(false);
                    editing = false;
                    selected = null;
                    host.editDone();
                    break;
            }
            if (i != BAR_ADD && i != BAR_DELETE && i != BAR_EDIT) hint = null;
            publishHudLayout();
            if (editing) host.layoutChanged();
            host.tick();
            invalidate();
            return true;
        }
        return false;
    }
    private String hint;  // a message under the bar instead of the usual one (until the next tap on the bar)

    // ---- dibujo -------------------------------------------------------------------------------------------------------

    @Override
    protected void onDraw(Canvas c) {
        if (dirtyGlyphs == -1L) syncAppearance(null);
        int alpha = Math.round(255 * cfg.opacity / 100f);
        if (editing && cfg.grid) {  // (faint lines, a stronger one every fifth)
            float g = gridStep();
            int n = 0;
            for (float gx = 0; gx <= getWidth(); gx += g, n++) {
                barPaint.setColor(n % 5 == 0 ? 0x50C49646 : 0x24C49646);
                c.drawRect(gx, 0, gx + 1, getHeight(), barPaint);
            }
            n = 0;
            for (float gy = 0; gy <= getHeight(); gy += g, n++) {
                barPaint.setColor(n % 5 == 0 ? 0x50C49646 : 0x24C49646);
                c.drawRect(0, gy, getWidth(), gy + 1, barPaint);
            }
        }
        for (Ctl ctl : CONTROLS) {
            if (!active(ctl)) continue;
            if (ctl == Ctl.LSTICK && floatingMode() && !floatingStick.active()) continue;
            if (ctl.hud()) {
                drawHudHandle(c, ctl);
                continue;
            }
            int a = alpha * cfg.alpha[ctl.ordinal()] / 100;
            if (editing && !cfg.shown[ctl.ordinal()]) a = a / 3;  // (escondido: se ve tenue, para poder enseñarlo)
            if (editing && ctl == selected) a = 255;
            if (!editing && ctl == Ctl.LSTICK && leftOwner != null) {
                float x = leftOwner.x0, y = leftOwner.y0, r = radius(ctl);
                c.save();
                c.translate(x-cx(ctl), y-cy(ctl));
                draw(c, ctl, a);
                c.restore();
                float dist = r*cfg.sprintDistance/100f;
                marker(c,x,y-dist,r,"R",sprint);
                if (cfg.runLock) marker(c,x,y-dist-.5f*r,r,"LOCK",armed);
            } else if (editing || !c.isHardwareAccelerated()) draw(c, ctl, a);
            else drawRetained(c, ctl, a);
            if (editing && ctl == selected) {  // (el elegido: un marco dorado de puntos)
                barPaint.setStyle(Paint.Style.STROKE);
                barPaint.setStrokeWidth(getHeight() * 0.004f);
                barPaint.setColor(Glyphs.GOLD);
                barPaint.setPathEffect(new android.graphics.DashPathEffect(new float[] {12, 8}, 0));
                float r = radius(ctl) * 1.25f;
                c.drawCircle(cx(ctl), cy(ctl), r, barPaint);
                barPaint.setPathEffect(null);
            }
        }
        if (!editing && locked) marker(c,cx(Ctl.LSTICK),cy(Ctl.LSTICK)-radius(Ctl.LSTICK)*1.25f,
                radius(Ctl.LSTICK),"LOCK",true);
        if (!editing && wheel != null) drawWheel(c);
        if (!editing && alpha>0) drawMapButton(c,alpha);
        if (editing) drawBar(c);
        else cfg.optional().actionWheel.draw(c, alpha);
        if (!editing && c.isHardwareAccelerated()) dirtyGlyphs = 0;
    }

    private final Paint hintPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private void marker(Canvas c,float x,float y,float r,String label,boolean on) {
        Paint p=hintPaint;
        p.setStyle(Paint.Style.FILL);
        p.setColor(on ? 0xe03eaa72 : 0xb05a381e);
        float w=label.length()>1 ? .38f*r : .215f*r;
        c.drawRoundRect(x-w,y-.21f*r,x+w,y+.21f*r,.20f*r,.20f*r,p);
        p.setTextAlign(Paint.Align.CENTER);
        p.setTextSize((label.length()>1 ? .20f : .25f)*r);
        p.setColor(0xffffeac0);
        c.drawText(label,x,y-(p.ascent()+p.descent())/2,p);
    }

    private void drawWheel(Canvas c) {
        float x=cx(Ctl.L), y=cy(Ctl.L), r=ringRadius();
        Paint p=hintPaint;
        p.setStyle(Paint.Style.STROKE);
        p.setStrokeWidth(getHeight()*.004f);
        p.setColor(cancelled ? 0xfffa615d : 0xbffad084);
        c.drawCircle(x,y,r,p);
        if (cancelled) {
            float d=r*.25f;
            c.drawLine(x-d,y-d,x+d,y+d,p);
            c.drawLine(x+d,y-d,x-d,y+d,p);
            return;
        }
        p.setStyle(Paint.Style.FILL);
        for (int i=0;i<8;i++) {
            double a=i*Math.PI/4;
            p.setColor(i==sector ? 0xff67ffb2 : 0xbffad084);
            p.setStyle(Paint.Style.STROKE); p.setStrokeWidth(r*(i==sector?.022f:.009f));
            c.drawCircle(x+r*.84f*(float)Math.cos(a),y+r*.84f*(float)Math.sin(a),
                    r*(i==sector ? .157f : .139f),p); p.setStyle(Paint.Style.FILL);
        }
    }

    private void drawRetained(Canvas canvas, Ctl ctl, int alpha) {
        int k = ctl.ordinal();
        Appearance appearance = artwork[k];
        if (appearance.node == null) appearance.node = new RenderNode(ctl.name());
        RenderNode node = appearance.node;
        if ((dirtyGlyphs & (1L << k)) != 0 || !node.hasDisplayList()) {
            node.setPosition(0, 0, getWidth(), getHeight());
            Canvas recording = node.beginRecording();
            try {
                draw(recording, ctl, alpha);
            } finally {
                node.endRecording();
            }
        }
        canvas.drawRenderNode(node);
    }

    void redrawOverlay() { super.invalidate(); }

    void drawBranch(Canvas c, Ctl ctl, int alpha, float x, float y, float r, Picture icon) {
        int k = ctl.ordinal();
        drawButton(c, ctl, alpha * cfg.alpha[k] / 100, x, y, r, icon == null ? null : icon.bitmap,
                true, animateControls && pressed(ctl));
    }

    private void draw(Canvas c, Ctl ctl, int a) {
        float x = cx(ctl), y = cy(ctl), r = radius(ctl);
        final int k = ctl.ordinal();
        Appearance state = artwork[k];
        boolean down = state.down;
        Picture icon = picture(ctl);
        Bitmap picture = icon == null ? null : icon.bitmap;
        boolean defaultRideIcon = picture == null && ctl == Ctl.PALAMUTE;
        if (defaultRideIcon) picture = cfg.optional().controlIcon(ctl);
        if (ctl == Ctl.WIREBUG_A || ctl == Ctl.WIREBUG_X || ctl == Ctl.WIREBUG_B || ctl == Ctl.WIREBUG_XA) {
            if (picture == null) picture = ctl == Ctl.WIREBUG_B ? wirebugB : wirebugAction;
            String text = Controls.names(cfg.optional().controlButtons(ctl, gameState, cfg.buttons(ctl)));
            glyphs.custom(c, x, y, r, cfg.shape[k] == 0 ? 1 : cfg.shape[k], 0,
                    text, false, down, a, Controls.COLOR_FILLS[cfg.color[k]], picture,
                    cfg.outline[k] / 100f, picture != null);
            if (picture != null) glyphs.keyLabel(c, text, x, y + r * 0.55f, r, a);
            return;
        }
        if (ctl == Ctl.MOD || ctl == Ctl.AUTO_ZR || ctl == Ctl.DPAD_TOGGLE || ctl == Ctl.PALAMUTE || ctl == Ctl.AUTO_RUN_R) {
            glyphs.custom(c, x, y, r, cfg.shape[k] == 0 ? 1 : cfg.shape[k], cfg.icon[k],
                    cfg.label[k] != null ? cfg.label[k] : ctl == Ctl.MOD ? "MOD" : ctl == Ctl.AUTO_RUN_R ? "跑" : Controls.label(ctl),
                    false, down, a, Controls.COLOR_FILLS[cfg.color[k]], picture,
                    cfg.outline[k] / 100f, defaultRideIcon || cfg.fit[k]);
            return;
        }
        if (ctl == Ctl.MENU && cfg.styled(ctl)) {  // (its gear, unless it has an icon or a label)
            glyphs.custom(c, x, y, r, cfg.shape[k] == 0 ? 1 : cfg.shape[k], cfg.icon[k], cfg.label[k], false, down, a,
                    Controls.COLOR_FILLS[cfg.color[k]], picture, cfg.outline[k] / 100f, cfg.fit[k]);
            return;
        }
        if (Controls.isButton(ctl) && (cfg.styled(ctl) || single(ctl))) {
            drawButton(c, ctl, a, x, y, r, picture, false, down);
            return;
        }
        switch (ctl) {
            case LSTICK:
                glyphs.stick(c, x, y, r, state.x, state.y, state.held, state.click, a, cfg.shape[k],
                        Controls.COLOR_FILLS[cfg.color[k]], cfg.outline[k] / 100f, picture, cfg.fit[k]);
                break;
            case RSTICK:
                glyphs.stick(c, x, y, r, state.x, state.y, state.held, state.click, a, cfg.shape[k],
                        Controls.COLOR_FILLS[cfg.color[k]], cfg.outline[k] / 100f, picture, cfg.fit[k]);
                break;
            case DPAD:
                glyphs.dpad(c, x, y, r, state.dirs, a, Controls.COLOR_FILLS[cfg.color[k]], cfg.outline[k] / 100f, picture,
                        cfg.fit[k]);
                break;
            case A: case B: case X: case Y:
                glyphs.face(c, x, y, r, ctl.name(), down, a);
                break;
            case L: case R:
                glyphs.shoulder(c, x, y, r * 2, r * 0.9f, ctl.name(), false, ctl == Ctl.L, down, a);
                break;
            case ZL: case ZR:
                glyphs.shoulder(c, x, y, r * 2, r * 1.3f, ctl.name(), true, ctl == Ctl.ZL, down, a);
                break;
            case MINUS:
                glyphs.small(c, x, y, r, Glyphs.Small.MINUS, down, a);
                break;
            case PLUS:
                glyphs.small(c, x, y, r, Glyphs.Small.PLUS, down, a);
                break;
            case MENU:
                glyphs.small(c, x, y, r, Glyphs.Small.MENU, down, a);
                break;
            case L3:
                glyphs.small(c, x, y, r, Glyphs.Small.L3, down || state.click, a);
                break;
            case R3:
                glyphs.small(c, x, y, r, Glyphs.Small.R3, down || state.click, a);
                break;
            default:
                glyphs.combo(c, x, y, r, Controls.names(cfg.combo[ctl.comboIndex()]), down, a);
                break;
        }
    }

    private void drawButton(Canvas c, Ctl ctl, int a, float x, float y, float r, android.graphics.Bitmap picture,
                            boolean branch, boolean down) {
        int k = ctl.ordinal();
        boolean customIcon = Controls.isCustomIcon(ctl, picture != null);
        int shape = cfg.shape[k];
        if (shape == 0) shape = !branch && !customIcon && ctl.combo() && !single(ctl) ? 2 : 1;
        String text = cfg.label[k] != null ? cfg.label[k]
                : ctl.combo() ? Controls.names(cfg.combo[ctl.comboIndex()]) : buttonText(ctl);
        glyphs.custom(c, x, y, r, shape, cfg.icon[k], text, !branch && cfg.hold[k], down, a, Controls.COLOR_FILLS[cfg.color[k]],
                picture, cfg.outline[k] / 100f, customIcon || cfg.fit[k]);
    }

    private boolean single(Ctl ctl) { return ctl.combo() && Long.bitCount(cfg.combo[ctl.comboIndex()]) == 1; }

    private static String buttonText(Ctl c) {
        switch (c) {
            case MINUS: return "−";
            case PLUS: return "+";
            default: return c.name();
        }
    }

    private boolean pressed(Ctl ctl) {
        for (Finger f : fingers) if (f.id >= 0 && f.ctl == ctl && !editing) return ctl != Ctl.MENU || !f.moved;
        return false;
    }
    private int dpadHeld() {
        int d = 0;
        for (Finger f : fingers) if (f.id >= 0 && f.ctl == Ctl.DPAD) d |= f.dirs;
        return d;
    }

    private void drawBar(Canvas c) {
        barText.setTextSize(getHeight() * 0.034f);
        barText.setTypeface(android.graphics.Typeface.create(android.graphics.Typeface.SERIF, android.graphics.Typeface.BOLD));
        for (int i = 0; i < BAR_ITEMS; i++) {
            if (!barVisible(i)) continue;
            RectF b = barItem(i);
            barPaint.setStyle(Paint.Style.FILL);
            barPaint.setColor(i == BAR_DONE ? 0xF0E2B65C : 0xF0281010);
            c.drawRect(b, barPaint);
            barPaint.setStyle(Paint.Style.STROKE);
            barPaint.setStrokeWidth(getHeight() * 0.003f);
            barPaint.setColor(Glyphs.BRONZE);
            c.drawRect(b, barPaint);
            barText.setColor(i == BAR_DONE ? Glyphs.DEEP : Glyphs.CREAM);
            Paint.FontMetrics m = barText.getFontMetrics();
            c.drawText(barLabel(i), b.centerX(), b.centerY() - (m.ascent + m.descent) / 2, barText);
        }
        // debajo, qué hacer
        barText.setTextSize(getHeight() * 0.03f);
        barText.setColor(Glyphs.CREAM);
        String hint = this.hint != null ? this.hint
                : selected == null ? (cfg.optional().hudAdjustmentEditing()
                        ? "Drag a HUD frame to move it; Reset restores the game positions."
                        : "Drag a control to move it; tap it to choose it, then Edit for its size and look.")
                                   : "Chosen: " + label(selected);
        rect.set(barItem(0).left, barItem(0).bottom, barItem(BAR_ITEMS - 1).right, barItem(0).bottom + getHeight() * 0.06f);
        c.drawText(hint, rect.centerX(), rect.centerY() + getHeight() * 0.012f, barText);
    }

    private String label(Ctl c) {
        String name = cfg.name(c);
        return c.combo() || name.length() <= 2 ? name : name.toLowerCase(java.util.Locale.ROOT);
    }

    private RectF hudBox(Ctl part) {
        refreshContent();
        float w = RiseHudEditor.width(part) * (contentRight - contentLeft);
        float h = RiseHudEditor.height(part) * (contentBottom - contentTop);
        return new RectF(cx(part) - w / 2, cy(part) - h / 2, cx(part) + w / 2, cy(part) + h / 2);
    }

    private void drawHudHandle(Canvas canvas, Ctl part) {
        RectF box = hudBox(part);
        barPaint.setStyle(Paint.Style.FILL);
        barPaint.setColor(part == selected ? 0x5547BBDD : 0x2547BBDD);
        canvas.drawRect(box, barPaint);
        barPaint.setStyle(Paint.Style.STROKE);
        barPaint.setStrokeWidth(Math.max(2, getHeight() * 0.003f));
        barPaint.setColor(part == selected ? Glyphs.GOLD : 0xCC62D5EF);
        canvas.drawRect(box, barPaint);
        barPaint.setStyle(Paint.Style.FILL);
        barText.setTextSize(getHeight() * 0.028f);
        barText.setColor(Glyphs.CREAM);
        canvas.drawText(Controls.label(part), box.centerX(), box.centerY(), barText);
    }
}

final class ShortcutGeometry {
    static float radius(float height,int percent,float unit,float scale) {
        float r=unit*scale*(percent/100f)/.70f;
        return Math.max(.10f*height,Math.min(.40f*height,r));
    }
    static String encode(float w,float h,float ratio,float lx,float ly,float ring,float dx,float dy,float pad) {
        // Exclude side or top bars, then convert device pixels to RE Engine HUD units.
        float cw=Math.max(1920f,1080f*ratio),ch=Math.max(1080f,1920f/ratio);
        float k=Math.max(cw/w,ch/h);
        float x0=(cw-w*k)/2f, y0=(ch-h*k)/2f;
        return "1 "+cw+" "+ch+" "+(x0+lx*k)+" "+(y0+ly*k)+" "+(ring*k)+" "+
                (x0+dx*k)+" "+(y0+dy*k)+" "+(pad*k);
    }
}
