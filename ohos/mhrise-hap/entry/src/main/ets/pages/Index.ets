import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { picker, fileIo as fs, fileUri, fileShare } from '@kit.CoreFileKit';
import { preferences } from '@kit.ArkData';
import mhrise from 'libmhrise.so';

const PREF_STORE: string = 'mhrise_prefs';
const K_GAME_DIR: string = 'game_dir';
const K_GAME_URI: string = 'game_uri';
const K_CFG_DIR: string = 'cfg_dir';
const K_CFG_URI: string = 'cfg_uri';

// MHRise NpadButton bits (from runtime/src/nnsdk/host.h / nn::hid): A=0,B=1,X=2,Y=3,
// L=4,R=5,ZL=6,ZR=7, Minus=8, Plus=9, LStick=10, RStick=11, DLeft=12, DRight=13, DUp=14, DDown=15.
const NPAD_A: number = 0;
const NPAD_B: number = 1;
const NPAD_X: number = 2;
const NPAD_Y: number = 3;
const NPAD_PLUS: number = 9;
const NPAD_MINUS: number = 8;
const NPAD_DUP: number = 14;
const NPAD_DDOWN: number = 15;
const NPAD_DLEFT: number = 12;
const NPAD_DRIGHT: number = 13;
const NPAD_L: number = 4;
const NPAD_R: number = 5;
const NPAD_ZL: number = 6;
const NPAD_ZR: number = 7;
const NPAD_LSTICK: number = 10;
const NPAD_RSTICK: number = 11;

@Entry
@Component
struct Index {
  @State private surfaceId: string = 'not-created';
  @State private status: string = 'idle';
  @State private playing: boolean = false;
  private startedSid: string = '';
  @State private gameDir: string = '';
  @State private cfgDir: string = '';
  private gameUri: string = '';
  private cfgUri: string = '';
  private xc: XComponentController = new XComponentController();
  private ctx: common.UIAbilityContext | null = null;
  private busy: boolean = false;
  // Hidden TextInput bridge for nn::swkbd (NnsdkText/ask_text).
  private textTimer: number = -1;
  private kbdReplay: boolean = false;
  @State private textEntry: boolean = false;
  @State private typedName: string = '';

  aboutToAppear(): void {
    this.ctx = getContext(this) as common.UIAbilityContext;
    // Create the game-data tree in our own filesDir so hdc -b can push into it
    // (hdc cannot create intermediate directories). startRuntime uses this as root.
    try {
      const root = this.ctx.filesDir + '/mhrise';
      for (const sub of ['', '/exefs', '/romfs', '/aoc']) {
        const dir = root + sub;
        if (!fs.accessSync(dir)) fs.mkdirSync(dir, true);
      }
      const cfgRoot = this.ctx.filesDir + '/config';
      if (!fs.accessSync(cfgRoot)) fs.mkdirSync(cfgRoot, true);
      this.cfgDir = cfgRoot;
    } catch (e) { /* ignore */ }
    void this.bootstrap();
    // Poll native for a pending text request; mount a 1x1 focused TextInput when asked.
    this.textTimer = setInterval(() => {
      try {
        const active: number = mhrise.isTextInput();
        if (active === 1 && !this.textEntry) {
          this.textEntry = true;
          let seed: string = '';
          try { seed = mhrise.currentText(); } catch (e0) { seed = ''; }
          this.typedName = seed;
        } else if (active === 0 && this.textEntry) {
          this.textEntry = false;
          this.typedName = '';
        }
      } catch (e) { /* native not loaded yet */ }
    }, 100);
  }

  aboutToDisappear(): void {
    if (this.textTimer >= 0) { clearInterval(this.textTimer); this.textTimer = -1; }
  }

  private err(e: Error): string {
    return e.message;
  }

  private async bootstrap(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null) return;
    try {
      const pref = await preferences.getPreferences(ctx, PREF_STORE);
      const gDir = await pref.get(K_GAME_DIR, '') as string;
      const gUri = await pref.get(K_GAME_URI, '') as string;
      const cDir = await pref.get(K_CFG_DIR, '') as string;
      const cUri = await pref.get(K_CFG_URI, '') as string;
      if (gDir.length > 0) this.gameDir = gDir;
      if (gUri.length > 0) this.gameUri = gUri;
      // Xth order: activate the persisted grant FIRST, then run the write probe.
      // (Probing before activate: after a restart the permission is not active
      // yet -> probe fails -> we wrongly "fall back" to sandbox config and
      // overwrite the saved cfg_dir/cfg_uri, so the setting never persists.)
      if (cUri.length > 0) {
        this.cfgUri = cUri;
        await this.activateGrant(cUri, true);
      }
      if (cDir.length > 0) {
        this.cfgDir = cDir;
        let writable: boolean = true;
        try {
          const probe: string = cDir + '/.mhrise_write_probe';
          const f: fs.File = fs.openSync(probe, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          fs.writeSync(f.fd, 'ok');
          fs.closeSync(f.fd);
          fs.unlinkSync(probe);
        } catch (e) { writable = false; }
        if (!writable && !cDir.startsWith(ctx.filesDir)) {
          this.cfgDir = ctx.filesDir + '/config';
          this.cfgUri = '';  // stale grant for the unwritable folder
          await this.savePref();  // persist the fallback so it stops reappearing
          this.status = 'saved config folder is not writable, using sandbox config';
        }
      }
      if (gUri.length > 0) {
        const alive = await this.grantAlive(gUri);
        if (!alive) this.status = 'game folder authorization expired, please reselect';
      }
      if (this.gameDir.length > 0) {
        this.status += (this.status.length > 0 ? ' | ' : '') + 'game: ' + this.gameDir + ' config: ' + this.cfgDir;
      }
      hilog.info(0x4D485249, 'MHRiseShell', 'restored game=%{public}s cfg=%{public}s', this.gameDir, this.cfgDir);
    } catch (e) {
      hilog.warn(0x4D485249, 'MHRiseShell', 'bootstrap failed: %{public}s', this.err(e));
    }
  }

  private async savePref(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null) return;
    try {
      const pref = await preferences.getPreferences(ctx, PREF_STORE);
      await pref.put(K_GAME_DIR, this.gameDir);
      await pref.put(K_GAME_URI, this.gameUri);
      await pref.put(K_CFG_DIR, this.cfgDir);
      await pref.put(K_CFG_URI, this.cfgUri);
      await pref.flush();
    } catch (e) {
      hilog.warn(0x4D485249, 'MHRiseShell', 'savePref failed: %{public}s', this.err(e));
    }
  }

  private mode(write: boolean): fileShare.OperationMode {
    return write
      ? (fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE)
      : fileShare.OperationMode.READ_MODE;
  }

  private async activateGrant(uri: string, write: boolean): Promise<void> {
    const pol: fileShare.PolicyInfo[] = [{ uri: uri, operationMode: this.mode(write) }];
    try { await fileShare.activatePermission(pol); } catch (e) { /* persisted grant may still work */ }
  }

  private async grantAlive(uri: string): Promise<boolean> {
    if (uri.length === 0) return false;
    const pol: fileShare.PolicyInfo[] = [{ uri: uri, operationMode: this.mode(false) }];
    try {
      const st = await fileShare.checkPersistentPermission(pol) as boolean[];
      if (st.length > 0 && st[0]) {
        await this.activateGrant(uri, false);
        return true;
      }
    } catch (e) { /* ignore */ }
    return false;
  }

  // Hidden TextInput reports the WHOLE buffer; forward only the delta to native
  // (insert = new tail, delete = backspaces, rewrite = clear + retype).
  private onKbdChange(v: string): void {
    const prev: string = this.typedName;
    if (v === prev) return;
    try {
      if (this.kbdReplay) { this.typedName = v; return; }
      if (v.length > prev.length && v.startsWith(prev)) {
        mhrise.textInput(v.substring(prev.length), 0);
      } else if (v.length < prev.length && prev.startsWith(v)) {
        for (let i: number = 0; i < prev.length - v.length; i++) mhrise.textInput('', 2);
      } else if (v.length > 0) {
        this.kbdReplay = true;
        for (let i: number = 0; i < prev.length; i++) mhrise.textInput('', 2);
        mhrise.textInput(v, 0);
        this.kbdReplay = false;
      } else {
        for (let i: number = 0; i < prev.length; i++) mhrise.textInput('', 2);
      }
    } catch (e) { hilog.warn(0x4D485249, 'MHRiseShell', 'kbd forward failed: %{public}s', this.err(e)); }
    this.typedName = v;
  }

  private onKbdSubmit(): void {
    try { mhrise.textInput('', 1); } catch (e) { /* ignore */ }
    try { this.typedName = mhrise.currentText(); } catch (e0) { /* ignore */ }
  }

  // dirKind=true selects the game folder (exefs/romfs/aoc, read-only);
  // dirKind=false selects the config folder (saves/settings, read-write) and probes writability.
  private async pick(dirKind: boolean): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null || this.busy) return;
    this.busy = true;
    try {
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FOLDER;
      const uris = await new picker.DocumentViewPicker(ctx).select(opt);
      if (uris.length === 0) {
        this.status = 'pick cancelled';
        return;
      }
      const uri = uris[0];
      let mapped: string = '';
      try { mapped = new fileUri.FileUri(uri).path; } catch (e0) { /* ignore */ }
      if (mapped.length === 0) {
        this.status = 'cannot resolve folder path';
        return;
      }
      const policies: fileShare.PolicyInfo[] = [{ uri: uri, operationMode: this.mode(!dirKind) }];
      try {
        await fileShare.persistPermission(policies);
        await fileShare.activatePermission(policies);
      } catch (e) {
        hilog.warn(0x4D485249, 'MHRiseShell', 'persist grant failed: %{public}s', this.err(e));
        await this.activateGrant(uri, !dirKind);
      }
      if (dirKind) {
        this.gameDir = mapped;
        this.gameUri = uri;
        this.status = 'game dir: ' + mapped;
      } else {
        let writable: boolean = false;
        try {
          const probe: string = mapped + '/.mhrise_write_probe';
          const f: fs.File = fs.openSync(probe, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          fs.writeSync(f.fd, 'ok');
          fs.closeSync(f.fd);
          fs.unlinkSync(probe);
          writable = true;
        } catch (e0) { /* ignore */ }
        if (!writable) {
          this.status = 'config folder is not writable: ' + mapped;
          return;
        }
        this.cfgDir = mapped;
        this.cfgUri = uri;
        this.status = 'config dir: ' + mapped;
      }
      await this.savePref();
      hilog.info(0x4D485249, 'MHRiseShell', 'folder selected: %{public}s', mapped);
    } catch (e) {
      this.status = 'pick failed: ' + this.err(e);
      hilog.error(0x4D485249, 'MHRiseShell', 'pick failed: %{public}s', this.err(e));
    } finally {
      this.busy = false;
    }
  }

  // Map a hardware key to an NpadButton bit. Arrow keys / Enter / Space cover the
  // minimal navigation set; the full gamepad mapping is TODO (GameControllerKit).
  // OHOS KeyCode values (@ohos.multimodalInput.keyCode).
  private keyToNpad(keyCode: number): number {
    switch (keyCode) {
      case 2054: return NPAD_A;       // KEYCODE_ENTER -> A (confirm)
      case 2050: return NPAD_A;       // KEYCODE_SPACE -> A
      case 2070: return NPAD_B;       // KEYCODE_ESCAPE -> B (back)
      case 2012: return NPAD_DUP;     // KEYCODE_DPAD_UP
      case 2013: return NPAD_DDOWN;   // KEYCODE_DPAD_DOWN
      case 2014: return NPAD_DLEFT;   // KEYCODE_DPAD_LEFT
      case 2015: return NPAD_DRIGHT;  // KEYCODE_DPAD_RIGHT
      case 2301: return NPAD_A;       // KEYCODE_BUTTON_A
      case 2302: return NPAD_B;       // KEYCODE_BUTTON_B
      case 2304: return NPAD_X;       // KEYCODE_BUTTON_X
      case 2305: return NPAD_Y;       // KEYCODE_BUTTON_Y
      case 2311: return NPAD_MINUS;   // KEYCODE_BUTTON_SELECT
      case 2312: return NPAD_PLUS;    // KEYCODE_BUTTON_START
      default: return -1;
    }
  }

  // Extract surface id + pixel size, then start the native loader (Xth-style:
  // the launcher page is replaced by a fullscreen XComponent first, then start).
  private onSurface(): void {
    if (!this.playing) return;
    try {
      const sid = this.xc.getXComponentSurfaceId();
      if (sid.length === 0) return;
      if (sid === this.startedSid) return;   // onLoad + onAreaChange both fire
      const rect = this.xc.getXComponentSurfaceRect();
      const w = rect.surfaceWidth;
      const h = rect.surfaceHeight;
      if (w <= 0 || h <= 0) return;
      this.startedSid = sid;
      this.surfaceId = sid;
      mhrise.setSurface(sid);
      hilog.info(0x4D485249, 'MHRiseShell', 'onSurface sid=%{public}s %{public}dx%{public}d',
        sid, w, h);
      this.status = 'starting | ' + w + 'x' + h;
      mhrise.startRuntime(this.gameDir, sid, this.cfgDir)
        .then((rc: number) => { this.status = 'rc=' + rc; })
        .catch((e: Error) => { this.status = 'error: ' + e.message; });
    } catch (e) {
      this.status = 'surface error: ' + this.err(e);
    }
  }

  private enterGame(): void {
    if (this.ctx === null) return;
    if (this.gameDir.length === 0 || !fs.accessSync(this.gameDir + '/exefs')) {
      this.status = 'game folder invalid: missing exefs/';
      return;
    }
    this.startedSid = '';
    this.status = 'loading...';
    this.playing = true;   // -> Stack swaps Launcher for fullscreen XComponent -> onSurface()
  }

  // ---- Virtual gamepad overlay (touch -> NnsdkInput buttons/sticks) ----
  // Left/right virtual sticks (x,y in -1..1); stick index 0=left, 1=right.
  private leftStickDown: boolean = false;
  private stickX: number = 0;
  private stickY: number = 0;
  private stickRadius: number = 44;
  private stickCenterX: number = 118;
  private stickCenterY: number = 196;

  private updateStick(dx: number, dy: number): void {
    const r = this.stickRadius;
    let x = dx / r; let y = dy / r;
    const len = Math.sqrt(x * x + y * y);
    if (len > 1) { x /= len; y /= len; }
    this.stickX = x; this.stickY = y;
    try { mhrise.setStick(0, x, y); } catch (e) { /* ignore */ }
  }

  private releaseStick(): void {
    this.leftStickDown = false;
    this.stickX = 0; this.stickY = 0;
    try { mhrise.setStick(0, 0, 0); } catch (e) { /* ignore */ }
  }

  private press(bit: number): void {
    try { mhrise.setButton(bit, true); } catch (e) { /* ignore */ }
  }
  private release(bit: number): void {
    try { mhrise.setButton(bit, false); } catch (e) { /* ignore */ }
  }

  // Compact translucent button. `bit` is the NpadButton index.
  @Builder
  PadBtn(label: string, bit: number, x: number, y: number, w: number, h: number, fs: number) {
    Text(label)
      .fontSize(fs)
      .fontColor('#E8D8B0')
      .backgroundColor('#7A2A1E1E')
      .borderRadius(8)
      .borderWidth(1.5)
      .borderColor('#C8A560')
      .textAlign(TextAlign.Center)
      .width(w)
      .height(h)
      .position({ x: x, y: y })
      .onTouch((e: TouchEvent) => {
        if (e.type === TouchType.Down) this.press(bit);
        else if (e.type === TouchType.Up || e.type === TouchType.Cancel) this.release(bit);
      })
  }

  @Builder
  StickBase() {
    // Left virtual stick: outer ring + inner knob.
    Stack() {
      Circle({ width: 120, height: 120 }).fill('#33FFFFFF').stroke('#99C8A560').strokeWidth(2)
      Circle({ width: 40, height: 40 }).fill('#CCE8D8B0')
        .translate({ x: this.stickX * this.stickRadius, y: this.stickY * this.stickRadius })
    }
    .width(120).height(120)
    .position({ x: this.stickCenterX - 60, y: this.stickCenterY - 60 })
    .onTouch((e: TouchEvent) => {
      const t = e.touches[0];
      if (t === undefined) return;
      if (e.type === TouchType.Down) {
        this.leftStickDown = true;
        this.updateStick(t.x - this.stickCenterX, t.y - this.stickCenterY);
      } else if (e.type === TouchType.Move && this.leftStickDown) {
        this.updateStick(t.x - this.stickCenterX, t.y - this.stickCenterY);
      } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
        this.releaseStick();
      }
    })
  }

  @Builder
  VirtualPad() {
    // Layout in vp; designed for a 2848x1320 landscape surface (~760x352 vp).
    Stack() {
      this.StickBase()
      // Face buttons (right cluster)
      this.PadBtn('A', NPAD_A, 620, 210, 56, 56, 22)
      this.PadBtn('B', NPAD_B, 548, 210, 56, 56, 22)
      this.PadBtn('X', NPAD_X, 548, 138, 56, 56, 22)
      this.PadBtn('Y', NPAD_Y, 620, 138, 56, 56, 22)
      // Shoulders
      this.PadBtn('L', NPAD_L, 40, 16, 64, 40, 18)
      this.PadBtn('R', NPAD_R, 656, 16, 64, 40, 18)
      this.PadBtn('ZL', NPAD_ZL, 16, 60, 56, 36, 15)
      this.PadBtn('ZR', NPAD_ZR, 688, 60, 56, 36, 15)
      // System
      this.PadBtn('−', NPAD_MINUS, 290, 16, 44, 40, 20)
      this.PadBtn('+', NPAD_PLUS, 380, 16, 44, 40, 20)
      // D-pad (left cluster)
      this.PadBtn('▲', NPAD_DUP, 124, 200, 44, 44, 18)
      this.PadBtn('▼', NPAD_DDOWN, 124, 288, 44, 44, 18)
      this.PadBtn('◀', NPAD_DLEFT, 76, 244, 44, 44, 18)
      this.PadBtn('▶', NPAD_DRIGHT, 172, 244, 44, 44, 18)
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.None)   // buttons still hit-test, the empty area passes through to XComponent
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.playing) {
        XComponent({
          id: 'mhrise_surface',
          type: XComponentType.SURFACE,
          controller: this.xc
        })
          .onLoad(() => {
            this.onSurface();
            try { this.getUIContext().getFocusController().requestFocus('mhrise_surface'); } catch (e) { /* ignore */ }
          })
          .onAreaChange((o: Area, n: Area) => { this.onSurface(); })
          .onDestroy(() => {
            this.surfaceId = 'not-created';
            this.startedSid = '';
            mhrise.setSurface('');
          })
          // Touch -> NnsdkInput.touch_* (state: 1 down, 0 up, 2 cancel).
          .onTouch((event: TouchEvent) => {
            const t = event.touches[0];
            if (t === undefined) return;
            let st: number = 0;
            if (event.type === TouchType.Down) st = 1;
            else if (event.type === TouchType.Up) st = 0;
            else if (event.type === TouchType.Cancel) st = 2;
            else if (event.type === TouchType.Move) st = 0;
            else return;
            try { mhrise.setTouch(t.x, t.y, st); } catch (e) { /* native not loaded */ }
          })
          .onKeyEvent((event: KeyEvent): boolean => {
            const bit = this.keyToNpad(event.keyCode);
            console.info('MHRiseShell keyEvent code=' + event.keyCode + ' type=' + event.type + ' bit=' + bit);
            if (bit < 0) return false;
            const down = event.type === KeyType.Down;
            try { mhrise.setButton(bit, down); } catch (e) { /* native not loaded */ }
            return true;
          })
          .id('mhrise_surface')
          .focusable(true)
          .defaultFocus(true)
          .width('100%')
          .height('100%')
      } else {
        this.Launcher()
      }
      if (this.playing) {
        this.VirtualPad()
      }
      if (this.textEntry) {
        // 1x1 near-transparent TextInput outside the visible area: the system
        // IME anchor for nn::swkbd requests. Mounted only while text is needed.
        TextInput({ text: this.typedName })
          .id('mhriseKbd')
          .width(1)
          .height(1)
          .opacity(0.01)
          .position({ x: -8, y: -8 })
          .caretColor(Color.Transparent)
          .onAppear(() => {
            try { this.getUIContext().getFocusController().requestFocus('mhriseKbd'); } catch (e) { /* ignore */ }
          })
          .onChange((v: string) => { this.onKbdChange(v); })
          .onSubmit(() => { this.onKbdSubmit(); })
      }
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  Launcher() {
    Column() {
      Text('MHRise Relink OHOS')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .height(24)
      Text('Native port · XComponent surface → NAPI → nier_run')
        .fontSize(11)
        .opacity(0.7)
        .height(16)

      Text('surface: ' + this.surfaceId).fontSize(10).height(14)
      Text('status: ' + this.status).fontSize(10).maxLines(2).height(30)
      Text('game: ' + (this.gameDir.length > 0 ? this.gameDir : '(not selected)'))
        .fontSize(9).maxLines(1).opacity(0.8).height(14)
      Text('config: ' + (this.cfgDir.length > 0 ? this.cfgDir : '(not selected)'))
        .fontSize(9).maxLines(1).opacity(0.8).height(14)

      Row() {
        Button('选游戏目录')
          .onClick(() => { this.pick(true); })
          .fontSize(12).height(32).margin(3)
        Button('选配置目录')
          .onClick(() => { this.pick(false); })
          .fontSize(12).height(32).margin(3)
      }

      Row() {
        Button('进入游戏')
          .fontSize(14).height(40)
          .onClick(() => { this.enterGame(); })
        Button('Stop').fontSize(12).height(36).onClick(() => { mhrise.stopRuntime(); this.status = 'stopping'; })
      }.margin(4)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  onBackPress(): boolean {
    if (this.textEntry) {
      try { mhrise.textInput('', 3); } catch (e) { /* ignore */ }
      this.textEntry = false;
      this.typedName = '';
      return true;
    }
    if (this.playing) {
      // leave the game view back to the launcher (native side stays as it was)
      this.playing = false;
      this.startedSid = '';
      return true;
    }
    return false;
  }
}
