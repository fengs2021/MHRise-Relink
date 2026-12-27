// 触屏按键的几何：逐行移植自 android/java/io/github/iamwilmar/mhriseport/
//   TouchPad.java  unit()/radius()/cx()/cy()/hit()
//   Controls.java  HOME 默认布局表
//
// 关键点（这是旧实现画得差的根因）：安卓所有尺寸都由**屏幕高**驱动
//   unit() = getHeight() * size / 100        size 默认 100
//   radius(c) = 系数 * unit() * scale(c)
// 旧鸿蒙实现先按 760×352 摆好再整体 scale，等于用 352 当基准，而真实屏高是 1320，
// 两者只有在设计面比例恰好等于屏幕比例时才等价；描边宽度还跟着 scale 一起被放大。
// 这里直接按屏幕像素算，不做整体缩放，每个数值与安卓一一对应。

// 与 Controls.HOME 同序（Ctl 枚举顺序），每项 { x, y, scale }，x/y 是占屏宽/屏高的比例
// Controls.java:57
export interface Place { x: number; y: number; s: number; }

export const HOME: Place[] = [
  { x: 0.12, y: 0.46, s: 1 },   // LSTICK
  { x: 0.73, y: 0.78, s: 1 },   // RSTICK
  { x: 0.26, y: 0.79, s: 1 },   // DPAD
  { x: 0.935, y: 0.46, s: 1 },  // A
  { x: 0.875, y: 0.60, s: 1 },  // B
  { x: 0.875, y: 0.32, s: 1 },  // X
  { x: 0.815, y: 0.46, s: 1 },  // Y
  { x: 0.16, y: 0.10, s: 1 },   // L
  { x: 0.84, y: 0.10, s: 1 },   // R
  { x: 0.05, y: 0.21, s: 1 },   // ZL
  { x: 0.95, y: 0.21, s: 1 },   // ZR
  { x: 0.42, y: 0.07, s: 1 },   // MINUS
  { x: 0.58, y: 0.07, s: 1 },   // PLUS
  { x: 0.045, y: 0.70, s: 1 },  // L3
  { x: 0.585, y: 0.90, s: 1 },  // R3
  { x: 0.50, y: 0.07, s: 1 },   // MENU
  { x: 0.34, y: 0.07, s: 1 },   // MOD
  { x: 0.20, y: 0.25, s: 0.8 }, // AUTO_ZR
  { x: 0.32, y: 0.60, s: 0.7 }, // DPAD_TOGGLE
  { x: 0.69, y: 0.36, s: 1 },   // COMBO1
  { x: 0.69, y: 0.56, s: 1 },   // COMBO2
  { x: 0.62, y: 0.36, s: 1 },   // COMBO3
  { x: 0.62, y: 0.56, s: 1 },   // COMBO4
  { x: 0.55, y: 0.36, s: 1 },   // COMBO5
  { x: 0.55, y: 0.56, s: 1 },   // COMBO6
  { x: 0.48, y: 0.36, s: 1 },   // COMBO7
  { x: 0.48, y: 0.56, s: 1 },   // COMBO8
  { x: 0.8964, y: 0.4571, s: 1 }, // WIREBUG_A
  { x: 0.8887, y: 0.3139, s: 1 }, // WIREBUG_X
  { x: 0.8887, y: 0.6000, s: 1 }, // WIREBUG_B
  { x: 0.36, y: 0.50, s: 0.8 },   // PALAMUTE
  { x: 0.045, y: 0.50, s: 0.8 },  // AUTO_RUN_R
  { x: 0.76, y: 0.60, s: 1 },     // WIREBUG_XA
];

// 控件种类，与 HOME 顺序一致
// 与 Controls.Ctl 同序（Controls.java:41）。顺序不能改：HOME/radiusOf/hitTest 都按这个下标取值，
// 布局也按 ordinal 存盘。
export enum Ctl {
  LSTICK = 0, RSTICK = 1, DPAD = 2,
  A = 3, B = 4, X = 5, Y = 6,
  L = 7, R = 8, ZL = 9, ZR = 10,
  MINUS = 11, PLUS = 12, L3 = 13, R3 = 14, MENU = 15, MOD = 16,
  AUTO_ZR = 17, DPAD_TOGGLE = 18,
  COMBO1 = 19, COMBO2 = 20, COMBO3 = 21, COMBO4 = 22,
  COMBO5 = 23, COMBO6 = 24, COMBO7 = 25, COMBO8 = 26,
  WIREBUG_A = 27, WIREBUG_X = 28, WIREBUG_B = 29,
  PALAMUTE = 30, AUTO_RUN_R = 31, WIREBUG_XA = 32,
}

// 中心点（ArkTS 不允许用对象字面量当类型，显式声明接口）
export interface Point { x: number; y: number; }

// radius（TouchPad.java:359）：控件的半径，L/R/ZL/ZR 是宽度的一半
export function radiusOf(c: Ctl, unit: number, scale: number): number {
  const u: number = unit * scale;
  switch (c) {
    case Ctl.LSTICK:
    case Ctl.RSTICK: return 0.15 * u;
    case Ctl.DPAD: return 0.13 * u;
    case Ctl.L: case Ctl.R: return 0.075 * u;
    case Ctl.ZL: case Ctl.ZR: return 0.06 * u;
    case Ctl.MINUS: case Ctl.PLUS: case Ctl.MENU: case Ctl.MOD:
    case Ctl.L3: case Ctl.R3: return 0.042 * u;
    case Ctl.A: case Ctl.B: case Ctl.X: case Ctl.Y: return 0.062 * u;
    // COMBO1..8 / WIREBUG_* / PALAMUTE / AUTO_* / DPAD_TOGGLE 走安卓的 default：0.06u（再乘 scale）
    default: return 0.06 * u;
  }
}

// unit()（TouchPad.java:316）：基准尺寸 = 屏高 * size/100
export function unitOf(screenH: number, size: number): number {
  return (screenH * size) / 100;
}

// cx / cy（TouchPad.java:324）：中心点 = 比例 × 屏宽/屏高
export function centerOf(c: Ctl, w: number, h: number): Point {
  const p: Place = HOME[c as number];
  const pt: Point = { x: p.x * w, y: p.y * h };
  return pt;
}

// hit（TouchPad.java:406）：命中判定，触达范围比视觉大一点（手指不精确）
// reach: 摇杆 1.35r，L/R 药丸 1.15r，其余 1.25r
export function hitTest(c: Ctl, px: number, py: number, w: number, h: number,
                        unit: number, scale: number): boolean {
  const ctr = centerOf(c, w, h);
  const r = radiusOf(c, unit, scale);
  let dx: number = px - ctr.x;
  let dy: number = py - ctr.y;
  const pill: boolean = (c === Ctl.L || c === Ctl.R);
  const reach: number = (c === Ctl.LSTICK || c === Ctl.RSTICK) ? r * 1.35
                      : pill ? r * 1.15
                      : r * 1.25;
  if (pill) dy *= 2.0;  // 药丸比高度宽
  return Math.sqrt(dx * dx + dy * dy) <= reach;
}

// hitAt：同 hitTest，但中心点由布局决定（编辑布局后控件不在 HOME 原位）。
export function hitTestAt(c: Ctl, px: number, py: number, ctr: Point,
                          unit: number, scale: number): boolean {
  const r = radiusOf(c, unit, scale);
  let dx: number = px - ctr.x;
  let dy: number = py - ctr.y;
  const pill: boolean = (c === Ctl.L || c === Ctl.R);
  const reach: number = (c === Ctl.LSTICK || c === Ctl.RSTICK) ? r * 1.35
                      : pill ? r * 1.15
                      : r * 1.25;
  if (pill) dy *= 2.0;
  return Math.sqrt(dx * dx + dy * dy) <= reach;
}

// DPAD 的 size：安卓 dpad() 收到的是 radius(DPAD)（TouchPad.java:1711 传 r）
export function dpadHalf(w: number, h: number, unit: number, scale: number): number {
  return radiusOf(Ctl.DPAD, unit, scale);
}

// 出生顺序（先画谁）：与安卓 onDraw 的遍历一致，底盘先、按键后
export const DRAW_ORDER: Ctl[] = [
  Ctl.LSTICK, Ctl.RSTICK, Ctl.DPAD,
  Ctl.L, Ctl.R, Ctl.ZL, Ctl.ZR,
  Ctl.MINUS, Ctl.PLUS, Ctl.MENU, Ctl.MOD, Ctl.L3, Ctl.R3,
  Ctl.AUTO_ZR, Ctl.AUTO_RUN_R, Ctl.DPAD_TOGGLE, Ctl.PALAMUTE,
  Ctl.COMBO1, Ctl.COMBO2, Ctl.COMBO3, Ctl.COMBO4,
  Ctl.COMBO5, Ctl.COMBO6, Ctl.COMBO7, Ctl.COMBO8,
  Ctl.WIREBUG_B, Ctl.WIREBUG_X, Ctl.WIREBUG_XA,
  Ctl.A, Ctl.B, Ctl.X, Ctl.Y,
];

// 翔虫组合键（Controls.java:48）
export function isWirebug(c: Ctl): boolean {
  return c === Ctl.WIREBUG_A || c === Ctl.WIREBUG_X || c === Ctl.WIREBUG_B || c === Ctl.WIREBUG_XA;
}

// 组合键（Controls.java:47）
export function isCombo(c: Ctl): boolean {
  return (c as number) >= (Ctl.COMBO1 as number) && (c as number) <= (Ctl.COMBO8 as number);
}

export function comboIndex(c: Ctl): number {
  return (c as number) - (Ctl.COMBO1 as number);
}
