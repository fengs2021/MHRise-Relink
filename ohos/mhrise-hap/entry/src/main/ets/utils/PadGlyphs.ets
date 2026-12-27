// 触屏按键的绘制，逐行移植自 android/java/io/github/iamwilmar/mhriseport/Glyphs.java
// 用笔画画出全部控件（不用图片）：酒红底、青铜描边、金色字；按下时填金色、字变酒红。
// alpha(0..255) 是整个控件的透明度。
//
// 为什么用 Canvas 而不是 Path 组件：ArkUI 的 Path 不支持 lineJoin/lineCap，描边宽度会被外层 scale 放大，
// 也无法真正挖孔（齿轮的内圈）。Canvas 的 arc/quadraticCurveTo/clip/fill/stroke 与安卓 Canvas 一一对应，
// 这样每个数值都能原样照抄。

// 调色板（Glyphs.java:13）
export const WINE: number = 0xFF4A1816;
export const DEEP: number = 0xFF281010;
export const BRONZE: number = 0xFFC49646;
export const GOLD: number = 0xFFE2B65C;
export const CREAM: number = 0xFFF0E4C8;

// Controls.COLOR_FILLS（Controls.java:110）：单键底色候选，0 = 默认酒红
export const COLOR_FILLS: number[] = [0, 0xFF101010, 0xFF8A1420, 0xFF14285A, 0xFF1E4A22, 0xFF4A1E5A, 0xFF3C4650, 0x01000000];

// 小圆按钮的种类（Glyphs.java:101 Small）
export enum Small { MINUS, PLUS, MENU, L3, R3 }

// withAlpha（Glyphs.java:34）：把颜色本身的 alpha 与控件透明度相乘，整数除法，与安卓一致
function withAlpha(color: number, alpha: number): number {
  const a: number = ((color >>> 24) * alpha) / 255;
  return ((color & 0x00FFFFFF) | ((Math.floor(a) & 0xFF) << 24)) >>> 0;
}

function css(color: number): string {
  const r: number = (color >>> 16) & 0xFF;
  const g: number = (color >>> 8) & 0xFF;
  const b: number = color & 0xFF;
  const a: number = (color >>> 24) & 0xFF;
  return `rgba(${r},${g},${b},${(a / 255).toFixed(4)})`;
}

// 安卓 Paint.FontMetrics 的替代：用 measureText 的上升/下降量算光学居中
// （Glyphs.label: cy - (ascent + descent) / 2）
export class PadGlyphs {
  // 描边与填充的状态（对应 Plate/fill/edge/ink/text 四支 Paint）
  private fill: string = '';
  private edge: string = '';
  private edgeWidth: number = 0;

  // plate（Glyphs.java:40）：酒红（按下则金色）+ 青铜描边
  private plate(ctx: CanvasRenderingContext2D, alpha: number, pressed: boolean, stroke: number): void {
    this.fill = css(withAlpha(pressed ? GOLD : WINE, pressed ? alpha : Math.floor((alpha * 9) / 10)));
    this.edge = css(withAlpha(BRONZE, alpha));
    this.edgeWidth = stroke;
  }

  // inkColor（Glyphs.java:45）
  private inkColor(alpha: number, pressed: boolean): number {
    return withAlpha(pressed ? DEEP : GOLD, alpha);
  }

  // label（Glyphs.java:47）：居中的字，按 FontMetrics 光学居中
  private label(ctx: CanvasRenderingContext2D, s: string, cx: number, cy: number, size: number, color: number): void {
    ctx.font = `${size}px HarmonyOS Sans SC, sans-serif`;
    ctx.fillStyle = css(color);
    ctx.textAlign = 'center';
    // textBaseline='alphabetic' 时，视觉中心 = cy - (ascent + descent)/2；
    // 安卓的 ascent 是负值、descent 是正值，Canvas 的 measureText 给的是正的 ascent。
    const m: TextMetrics = ctx.measureText(s);
    const ascent: number = m.fontBoundingBoxAscent !== undefined ? m.fontBoundingBoxAscent : size * 0.8;
    const descent: number = m.fontBoundingBoxDescent !== undefined ? m.fontBoundingBoxDescent : size * 0.2;
    ctx.textBaseline = 'alphabetic';
    ctx.fillText(s, cx, cy + (ascent - descent) / 2);
  }

  // custom（Glyphs.java:284）：布局编辑器里选的外观——形状 1 圆 / 2 圆角方 / 3 方，
  // 图标（Controls.ICONS，0 = 不画）、文字，hold 时右上角一个小菱形。
  // plateColor 是替代酒红的底色（0 = 用酒红），outline 是描边倍率。
  custom(ctx: CanvasRenderingContext2D, cx: number, cy: number, r: number, shape: number, icon: number,
         text: string, hold: boolean, pressed: boolean, alpha: number, plateColor: number,
         outline: number): void {
    this.plate(ctx, alpha, pressed, r * 0.07 * outline);
    let fill: string = this.fill;
    if (plateColor !== 0 && !pressed) fill = css(withAlpha(plateColor, Math.floor((alpha * 9) / 10)));
    const round: number = shape === 1 ? r : shape === 2 ? r * 0.38 : r * 0.08;
    // 安卓这里总是画填充（没有 picture 参数后，plateColor=0 也要有酒红底）
    ctx.fillStyle = fill;
    this.roundRect(ctx, cx - r, cy - r, r * 2, r * 2, round);
    ctx.fill();
    if (outline > 0) {
      ctx.lineWidth = r * 0.07 * outline;
      ctx.strokeStyle = this.edge;
      this.roundRect(ctx, cx - r, cy - r, r * 2, r * 2, round);
      ctx.stroke();
    }
    const color: number = this.inkColor(alpha, pressed);
    if (icon > 0) {
      this.padIcon(ctx, cx, cy, r * 0.55, icon, color, r * 0.07 * outline);
    } else if (text === null || text === undefined) {
      // 没图标也没字 = MENU 的齿轮
      this.gear(ctx, cx, cy, r * 0.62, color, pressed ? GOLD : plateColor !== 0 ? plateColor : WINE, alpha);
    } else {
      let size: number = r * (text.length <= 2 ? 0.95 : text.length <= 4 ? 0.62 : text.length <= 7 ? 0.44 : 0.32);
      ctx.font = `${size}px HarmonyOS Sans SC, sans-serif`;
      const width: number = ctx.measureText(text).width;
      if (width > r * 1.8) size *= (r * 1.8) / width;
      this.label(ctx, text, cx, cy, size, color);
    }
    if (hold) {
      // 右上角菱形：表示"点一下保持"
      const mx: number = cx + r * 0.62, my: number = cy - r * 0.62, d: number = r * 0.16;
      ctx.beginPath();
      ctx.moveTo(mx, my - d);
      ctx.lineTo(mx + d, my);
      ctx.lineTo(mx, my + d);
      ctx.lineTo(mx - d, my);
      ctx.closePath();
      ctx.fillStyle = css(color);
      ctx.fill();
    }
  }

  // icon（Glyphs.java:352）：10 种矢量图标，s 是半径。pw 是描边宽度（原实现 s*0.16，这里按 outline 缩放）。
  padIcon(ctx: CanvasRenderingContext2D, cx: number, cy: number, s: number, icon: number,
          color: number, stroke: number): void {
    const ink: string = css(color);
    ctx.fillStyle = ink;
    ctx.strokeStyle = ink;
    ctx.lineWidth = Math.max(1, s * 0.16);
    if (icon >= 1 && icon <= 4) {
      // 箭头：1 上 2 下 3 左 4 右（三角头 + 细杆）
      const sx: number = icon === 3 ? -1 : icon === 4 ? 1 : 0;
      const sy: number = icon === 1 ? -1 : icon === 2 ? 1 : 0;
      ctx.beginPath();
      ctx.moveTo(cx + sx * s, cy + sy * s);
      ctx.lineTo(cx + sy * s * 0.8, cy + sx * s * 0.8);
      ctx.lineTo(cx - sy * s * 0.8, cy - sx * s * 0.8);
      ctx.closePath();
      ctx.fill();
      const half: number = s * 0.22;
      const ax: number = cx - sx * s * 0.9, ay: number = cy - sy * s * 0.9;
      ctx.fillRect(Math.min(ax, cx) - (sx === 0 ? half : 0), Math.min(ay, cy) - (sy === 0 ? half : 0),
        Math.abs(ax - cx) + (sx === 0 ? half * 2 : 0), Math.abs(ay - cy) + (sy === 0 ? half * 2 : 0));
      return;
    }
    if (icon === 5) {
      // 五角星
      ctx.beginPath();
      for (let i = 0; i < 10; i++) {
        const a: number = -Math.PI / 2 + (Math.PI * i) / 5;
        const rr: number = i % 2 === 0 ? s : s * 0.42;
        const x: number = cx + Math.cos(a) * rr, y: number = cy + Math.sin(a) * rr;
        if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
      }
      ctx.closePath();
      ctx.fill();
      return;
    }
    if (icon === 6) {
      // 菱形
      ctx.beginPath();
      ctx.moveTo(cx, cy - s);
      ctx.lineTo(cx + s * 0.75, cy);
      ctx.lineTo(cx, cy + s);
      ctx.lineTo(cx - s * 0.75, cy);
      ctx.closePath();
      ctx.fill();
      return;
    }
    if (icon === 7) {
      // 盾牌：平顶尖底
      ctx.beginPath();
      ctx.moveTo(cx - s * 0.8, cy - s * 0.8);
      ctx.lineTo(cx + s * 0.8, cy - s * 0.8);
      ctx.lineTo(cx + s * 0.8, cy);
      ctx.quadraticCurveTo(cx + s * 0.7, cy + s * 0.65, cx, cy + s);
      ctx.quadraticCurveTo(cx - s * 0.7, cy + s * 0.65, cx - s * 0.8, cy);
      ctx.closePath();
      ctx.stroke();
      return;
    }
    if (icon === 8) {
      // 刀：刃 + 护手 + 柄
      ctx.beginPath();
      ctx.moveTo(cx, cy - s);
      ctx.lineTo(cx + s * 0.2, cy - s * 0.7);
      ctx.lineTo(cx + s * 0.2, cy + s * 0.35);
      ctx.lineTo(cx - s * 0.2, cy + s * 0.35);
      ctx.lineTo(cx - s * 0.2, cy - s * 0.7);
      ctx.closePath();
      ctx.fill();
      ctx.fillRect(cx - s * 0.6, cy + s * 0.35, s * 1.2, s * 0.15);
      ctx.fillRect(cx - s * 0.12, cy + s * 0.5, s * 0.24, s * 0.5);
      return;
    }
    if (icon === 9) {
      // 准星
      ctx.beginPath();
      ctx.arc(cx, cy, s * 0.62, 0, Math.PI * 2);
      ctx.stroke();
      ctx.fillRect(cx - s, cy - s * 0.07, s * 0.7, s * 0.14);
      ctx.fillRect(cx + s * 0.3, cy - s * 0.07, s * 0.7, s * 0.14);
      ctx.fillRect(cx - s * 0.07, cy - s, s * 0.14, s * 0.7);
      ctx.fillRect(cx - s * 0.07, cy + s * 0.3, s * 0.14, s * 0.7);
      return;
    }
    // 10 冲刺：两个向右的折角
    for (let k = 0; k < 2; k++) {
      const ox: number = cx - s * 0.45 + k * s * 0.7;
      ctx.beginPath();
      ctx.moveTo(ox - s * 0.3, cy - s * 0.75);
      ctx.lineTo(ox + s * 0.35, cy);
      ctx.lineTo(ox - s * 0.3, cy + s * 0.75);
      ctx.stroke();
    }
    void stroke;
  }

  // combo（Glyphs.java:445）：两个交错的环 + 下方提示按哪些键（"A+X"）
  combo(ctx: CanvasRenderingContext2D, cx: number, cy: number, r: number, buttons: string,
        pressed: boolean, alpha: number): void {
    this.plate(ctx, alpha, pressed, r * 0.07);
    ctx.fillStyle = this.fill;
    this.roundRect(ctx, cx - r, cy - r * 0.8, r * 2, r * 1.6, r * 0.45);
    ctx.fill();
    ctx.strokeStyle = this.edge;
    ctx.lineWidth = r * 0.07;
    ctx.stroke();
    const color: number = this.inkColor(alpha, pressed);
    ctx.strokeStyle = css(color);
    ctx.lineWidth = r * 0.07;
    ctx.beginPath();
    ctx.arc(cx - r * 0.2, cy - r * 0.28, r * 0.26, 0, Math.PI * 2);
    ctx.stroke();
    ctx.beginPath();
    ctx.arc(cx + r * 0.2, cy - r * 0.28, r * 0.26, 0, Math.PI * 2);
    ctx.stroke();
    const size: number = r * (buttons.length <= 3 ? 0.55 : buttons.length <= 6 ? 0.42 : 0.32);
    this.label(ctx, buttons, cx, cy + r * 0.38, size, color);
  }

  // keyLabel（Glyphs.java:53）：按键值的小药丸（如「LB」）
  keyLabel(ctx: CanvasRenderingContext2D, value: string, cx: number, cy: number, r: number, alpha: number): void {
    if (value === null || value === undefined || value.length === 0) return;
    const size: number = r * 0.32;
    ctx.font = `${size}px HarmonyOS Sans SC, sans-serif`;
    const textW: number = ctx.measureText(value).width;
    const width: number = Math.min(r * 1.8, textW + r * 0.28);
    const height: number = r * 0.48;
    ctx.fillStyle = css(withAlpha(DEEP, Math.floor((alpha * 9) / 10)));
    this.roundRect(ctx, cx - width / 2, cy - height / 2, width, height, height / 2);
    ctx.fill();
    this.label(ctx, value, cx, cy, size, withAlpha(CREAM, alpha));
  }

  // face（Glyphs.java:66）：A/B/X/Y，圆盘 + 内环 + 字母
  face(ctx: CanvasRenderingContext2D, cx: number, cy: number, r: number, letter: string,
       pressed: boolean, alpha: number): void {
    this.plate(ctx, alpha, pressed, r * 0.07);
    // 外圆
    ctx.beginPath();
    ctx.arc(cx, cy, r, 0, Math.PI * 2);
    ctx.fillStyle = this.fill;
    ctx.fill();
    // 外描边
    ctx.lineWidth = this.edgeWidth;
    ctx.strokeStyle = this.edge;
    ctx.stroke();
    // 内环（0.82r，青铜半透明）
    ctx.beginPath();
    ctx.arc(cx, cy, r * 0.82, 0, Math.PI * 2);
    ctx.lineWidth = r * 0.025;
    ctx.strokeStyle = css(withAlpha(BRONZE, Math.floor(alpha / 2)));
    ctx.stroke();
    this.label(ctx, letter, cx, cy, r * 1.05, this.inkColor(alpha, pressed));
  }

  // shoulder（Glyphs.java:76）：L/R 是药丸；ZL/ZR 是扳机，外侧抬起
  shoulder(ctx: CanvasRenderingContext2D, cx: number, cy: number, w: number, h: number, name: string,
           trigger: boolean, left: boolean, pressed: boolean, alpha: number): void {
    this.plate(ctx, alpha, pressed, h * 0.08);
    const l: number = cx - w / 2, r: number = cx + w / 2, t: number = cy - h / 2, b: number = cy + h / 2;
    ctx.beginPath();
    if (trigger) {
      const lift: number = h * 0.35;                       // 外侧抬起的量
      const outer: number = left ? l : r;
      const inner: number = left ? r : l;
      const dir: number = left ? 1 : -1;
      ctx.moveTo(inner, b);
      ctx.lineTo(outer + dir * h * 0.45, b);
      ctx.quadraticCurveTo(outer, b, outer, b - h * 0.45);
      ctx.lineTo(outer, t + h * 0.1);
      ctx.quadraticCurveTo(outer, t - lift, outer + dir * w * 0.45, t - lift * 0.4);
      ctx.quadraticCurveTo(inner - dir * w * 0.1, t, inner, t + h * 0.15);
      ctx.closePath();
    } else {
      // addRoundRect(box, h/2, h/2)：整高圆角即药丸
      this.roundRectPath(ctx, l, t, w, h, h / 2);
    }
    ctx.fillStyle = this.fill;
    ctx.fill();
    ctx.lineWidth = this.edgeWidth;
    ctx.strokeStyle = this.edge;
    ctx.stroke();
    this.label(ctx, name, cx, cy + (trigger ? h * 0.05 : 0), h * 0.62, this.inkColor(alpha, pressed));
  }

  // small（Glyphs.java:103）：−、+、菜单齿轮、L3/R3
  small(ctx: CanvasRenderingContext2D, cx: number, cy: number, r: number, kind: Small,
        pressed: boolean, alpha: number): void {
    this.plate(ctx, alpha, pressed, r * 0.09);
    ctx.beginPath();
    ctx.arc(cx, cy, r, 0, Math.PI * 2);
    ctx.fillStyle = this.fill;
    ctx.fill();
    ctx.lineWidth = this.edgeWidth;
    ctx.strokeStyle = this.edge;
    ctx.stroke();

    const color: number = this.inkColor(alpha, pressed);
    const bar: number = r * 0.5, thick: number = r * 0.16;
    if (kind === Small.MINUS) {
      ctx.fillStyle = css(color);
      this.roundRect(ctx, cx - bar, cy - thick / 2, bar * 2, thick, thick / 2);
      ctx.fill();
    } else if (kind === Small.PLUS) {
      ctx.fillStyle = css(color);
      this.roundRect(ctx, cx - bar, cy - thick / 2, bar * 2, thick, thick / 2);
      ctx.fill();
      this.roundRect(ctx, cx - thick / 2, cy - bar, thick, bar * 2, thick / 2);
      ctx.fill();
    } else if (kind === Small.MENU) {
      this.gear(ctx, cx, cy, r * 0.62, color, pressed ? GOLD : WINE, alpha);
    } else {
      // L3 / R3：从上方看的摇杆帽 + 名字
      ctx.beginPath();
      ctx.arc(cx, cy - r * 0.22, r * 0.36, 0, Math.PI * 2);
      ctx.lineWidth = r * 0.08;
      ctx.strokeStyle = css(color);
      ctx.stroke();
      ctx.beginPath();
      ctx.arc(cx, cy - r * 0.22, r * 0.14, 0, Math.PI * 2);
      ctx.fillStyle = css(color);
      ctx.fill();
      this.label(ctx, kind === Small.L3 ? 'L3' : 'R3', cx, cy + r * 0.45, r * 0.46, color);
    }
  }

  // gear（Glyphs.java:135）：八齿齿轮，中心扣一个孔色圆。
  // 注意安卓不是"挖空"：它先填齿轮路径，再用 hole 颜色画一个实心圆盖上去。
  // 所以按下时孔会跟 hole 一起变金（挖空就会露出下层画面，按下也不变色）——必须照抄这个盖法。
  gear(ctx: CanvasRenderingContext2D, cx: number, cy: number, r: number, color: number,
       hole: number, alpha: number): void {
    const teeth: number = 8;
    ctx.beginPath();
    for (let i = 0; i < teeth * 2; i++) {
      const a0: number = (Math.PI * 2 * i) / (teeth * 2) - Math.PI / (teeth * 2);
      const a1: number = a0 + Math.PI / teeth;
      const rr: number = i % 2 === 0 ? r : r * 0.76;
      const x0: number = cx + Math.cos(a0) * rr, y0: number = cy + Math.sin(a0) * rr;
      if (i === 0) ctx.moveTo(x0, y0);
      else ctx.lineTo(x0, y0);
      ctx.lineTo(cx + Math.cos(a1) * rr, cy + Math.sin(a1) * rr);
    }
    ctx.closePath();
    ctx.fillStyle = css(color);
    ctx.fill();
    // 孔：安卓用孔色实心圆盖住（不是镂空）
    ctx.beginPath();
    ctx.arc(cx, cy, r * 0.34, 0, Math.PI * 2);
    ctx.fillStyle = css(withAlpha(hole, alpha));
    ctx.fill();
  }

  // dpad（Glyphs.java:161）：十字 + 四臂箭头 + 中心铜点；dirs 是被按下的臂（bit0 上、1 下、2 左、3 右）
  dpad(ctx: CanvasRenderingContext2D, cx: number, cy: number, half: number, dirs: number,
       alpha: number, plateColor: number, outline: number): void {
    const arm: number = half * 0.36;
    ctx.beginPath();
    ctx.moveTo(cx - arm, cy - half);
    ctx.lineTo(cx + arm, cy - half);
    ctx.lineTo(cx + arm, cy - arm);
    ctx.lineTo(cx + half, cy - arm);
    ctx.lineTo(cx + half, cy + arm);
    ctx.lineTo(cx + arm, cy + arm);
    ctx.lineTo(cx + arm, cy + half);
    ctx.lineTo(cx - arm, cy + half);
    ctx.lineTo(cx - arm, cy + arm);
    ctx.lineTo(cx - half, cy + arm);
    ctx.lineTo(cx - half, cy - arm);
    ctx.lineTo(cx - arm, cy - arm);
    ctx.closePath();

    this.plate(ctx, alpha, false, half * 0.05 * outline);
    if (plateColor !== 0) this.fill = css(withAlpha(plateColor, Math.floor((alpha * 9) / 10)));
    ctx.fillStyle = this.fill;
    ctx.fill();

    // 按下的臂涂金
    ctx.fillStyle = css(withAlpha(GOLD, alpha));
    if ((dirs & 1) !== 0) { ctx.fillRect(cx - arm, cy - half, arm * 2, half - arm); }
    if ((dirs & 2) !== 0) { ctx.fillRect(cx - arm, cy + arm, arm * 2, half - arm); }
    if ((dirs & 4) !== 0) { ctx.fillRect(cx - half, cy - arm, half - arm, arm * 2); }
    if ((dirs & 8) !== 0) { ctx.fillRect(cx + arm, cy - arm, half - arm, arm * 2); }

    if (outline > 0) {
      ctx.lineWidth = this.edgeWidth;
      ctx.strokeStyle = this.edge;
      ctx.lineJoin = 'round';
      ctx.stroke();
    }

    // 箭头（Glyphs.java:200）：tip 0.82half、base 0.52half、宽 arm*0.62、基点横移 arm*0.35
    const tip: number = half * 0.82, base: number = half * 0.52, w: number = arm * 0.62;
    for (let d = 0; d < 4; d++) {
      const pressedArm: boolean = (dirs & (1 << d)) !== 0;
      const sx: number = d === 2 ? -1 : d === 3 ? 1 : 0;
      const sy: number = d === 0 ? -1 : d === 1 ? 1 : 0;
      ctx.beginPath();
      ctx.moveTo(cx + sx * tip, cy + sy * tip);
      ctx.lineTo(cx + sx * base + sy * w, cy + sy * base + sx * w);
      ctx.lineTo(cx + sx * base - sy * w, cy + sy * base - sx * w);
      ctx.closePath();
      ctx.fillStyle = css(this.inkColor(alpha, pressedArm));
      ctx.fill();
    }
    // 中心铜点
    ctx.beginPath();
    ctx.arc(cx, cy, arm * 0.35, 0, Math.PI * 2);
    ctx.fillStyle = css(withAlpha(BRONZE, alpha));
    ctx.fill();
  }

  // stick（Glyphs.java:222）：底盘 + 八向刻度 + 摇杆帽
  stick(ctx: CanvasRenderingContext2D, cx: number, cy: number, r: number, kx: number, ky: number,
        held: boolean, pressed: boolean, alpha: number, shape: number, plateColor: number,
        outline: number): void {
    // shape: 0/1 圆角矩形（半径 r），2 圆角（0.38r），3 近方（0.08r）
    const round: number = shape <= 1 ? r : shape === 2 ? r * 0.38 : r * 0.08;
    ctx.fillStyle = css(withAlpha(plateColor !== 0 ? plateColor : DEEP, Math.floor((alpha * 7) / 10)));
    this.roundRect(ctx, cx - r, cy - r, r * 2, r * 2, round);
    ctx.fill();

    if (outline > 0) {
      ctx.lineWidth = r * 0.035 * outline;
      ctx.strokeStyle = css(withAlpha(BRONZE, alpha));
      this.roundRect(ctx, cx - r, cy - r, r * 2, r * 2, round);
      ctx.stroke();
      ctx.beginPath();
      ctx.arc(cx, cy, r * 0.70, 0, Math.PI * 2);
      ctx.lineWidth = r * 0.015 * outline;
      ctx.strokeStyle = css(withAlpha(BRONZE, Math.floor(alpha / 2)));
      ctx.stroke();
    }

    // 八个方向的菱形刻度（长短交替：偶数 0.06r、奇数 0.04r）
    for (let i = 0; i < 8 && outline > 0; i++) {
      const a: number = (Math.PI / 4) * i;
      const mx: number = cx + Math.cos(a) * r * 0.86, my: number = cy + Math.sin(a) * r * 0.86;
      const d: number = r * (i % 2 === 0 ? 0.06 : 0.04);
      ctx.beginPath();
      ctx.moveTo(mx, my - d);
      ctx.lineTo(mx + d, my);
      ctx.lineTo(mx, my + d);
      ctx.lineTo(mx - d, my);
      ctx.closePath();
      ctx.fillStyle = css(withAlpha(BRONZE, Math.floor((alpha * 3) / 4)));
      ctx.fill();
    }

    // 摇杆帽（0.42r），位移上限 r - knob*0.6
    const knob: number = r * 0.42;
    const x: number = cx + kx * (r - knob * 0.6), y: number = cy + ky * (r - knob * 0.6);
    this.plate(ctx, alpha, pressed, knob * 0.1 * outline);
    if (plateColor !== 0 && !pressed) this.fill = css(withAlpha(plateColor, alpha));
    if (held && !pressed) this.fill = css(withAlpha(plateColor !== 0 ? plateColor : 0xFF6A2A22, alpha));
    ctx.beginPath();
    ctx.arc(x, y, knob, 0, Math.PI * 2);
    ctx.fillStyle = this.fill;
    ctx.fill();
    if (outline > 0) {
      ctx.lineWidth = this.edgeWidth;
      ctx.strokeStyle = this.edge;
      ctx.stroke();
    }
    // 橡胶握环 0.62knob + 圆心 0.12knob
    ctx.beginPath();
    ctx.arc(x, y, knob * 0.62, 0, Math.PI * 2);
    ctx.lineWidth = knob * 0.06;
    ctx.strokeStyle = css(this.inkColor(alpha, pressed));
    ctx.stroke();
    ctx.beginPath();
    ctx.arc(x, y, knob * 0.12, 0, Math.PI * 2);
    ctx.fillStyle = css(this.inkColor(alpha, pressed));
    ctx.fill();
  }

  // ---- 路径小工具 ----

  // 圆角矩形路径（对应 Path.addRoundRect）
  private roundRectPath(ctx: CanvasRenderingContext2D, x: number, y: number, w: number, h: number, r: number): void {
    const rr: number = Math.min(r, w / 2, h / 2);
    ctx.moveTo(x + rr, y);
    ctx.lineTo(x + w - rr, y);
    ctx.arcTo(x + w, y, x + w, y + rr, rr);
    ctx.lineTo(x + w, y + h - rr);
    ctx.arcTo(x + w, y + h, x + w - rr, y + h, rr);
    ctx.lineTo(x + rr, y + h);
    ctx.arcTo(x, y + h, x, y + h - rr, rr);
    ctx.lineTo(x, y + rr);
    ctx.arcTo(x, y, x + rr, y, rr);
    ctx.closePath();
  }

  private roundRect(ctx: CanvasRenderingContext2D, x: number, y: number, w: number, h: number, r: number): void {
    ctx.beginPath();
    this.roundRectPath(ctx, x, y, w, h, r);
  }
}
