"use client";

import qrcode from "qrcode-generator";
import { EVENT_NAME, EVENT_SUBTITLE, fullDateLabel, longTime, timeRange } from "./content";
import { jpegToPdf } from "./pdf";
import type { Certificate, GuestEvent, GuestInvitation } from "./types";

/** رسم بطاقتي الدعوة والدخول كصورتين للتحميل، بنفس مقاسات النموذج المعتمد. */
const BASE = process.env.NEXT_PUBLIC_BASE_PATH || "";
export const INVITE_IMAGE = `${BASE}/invitation/invite.jpg`;
export const TOP_IMAGE = `${BASE}/invitation/top.jpg`;
/** شكل شارة VIP: يُستخدم في الصفحة وفي الصورة. */
export const VIP_SHAPE = "M0 0H180V79H62Q46 79 34 69L12 50Q0 40 0 24Z";

const images = new Map<string, Promise<HTMLImageElement>>();
function loadImage(src: string) {
  let p = images.get(src);
  if (!p) {
    p = new Promise<HTMLImageElement>((resolve, reject) => {
      const i = new Image();
      i.onload = () => resolve(i);
      i.onerror = reject;
      i.src = src;
    });
    p.catch(() => images.delete(src));
    images.set(src, p);
  }
  return p;
}

const family = () =>
  getComputedStyle(document.body).getPropertyValue("--font-handicrafts").trim() || "Tahoma";

function canvas(w: number, h: number): [HTMLCanvasElement, CanvasRenderingContext2D] {
  const c = document.createElement("canvas");
  c.width = w;
  c.height = h;
  const x = c.getContext("2d")!;
  x.direction = "rtl";
  return [c, x];
}
const toJpeg = (c: HTMLCanvasElement) =>
  new Promise<Blob>((ok, no) => c.toBlob((b) => (b ? ok(b) : no(new Error("jpeg"))), "image/jpeg", 0.95));
const font = (x: CanvasRenderingContext2D, size: number, bold = true) => {
  x.font = `${bold ? 700 : 400} ${size}px ${family()}, Tahoma, sans-serif`;
};
const loadFonts = (text: string) =>
  Promise.all([
    document.fonts.load(`700 40px ${family()}`, text),
    document.fonts.load(`400 40px ${family()}`, text),
  ]);

/** الاسم في سطر واحد، وإن طال يصغر ثم ينقسم على سطرين متوازنين. */
function putName(x: CanvasRenderingContext2D, name: string, cx: number, cy: number, max: number, hi: number, lo: number) {
  x.textAlign = "center";
  x.fillStyle = "#fecb67";
  const width = (t: string) => x.measureText(t).width;
  let size = hi;
  let lines = [name];
  font(x, size);
  while (size > lo && width(name) > max) font(x, --size);
  if (width(name) > max) {
    const words = name.split(/\s+/);
    let best = Infinity;
    for (let k = 1; k < words.length; k++) {
      const pair = [words.slice(0, k).join(" "), words.slice(k).join(" ")];
      const w = Math.max(...pair.map(width));
      if (w < best) {
        best = w;
        lines = pair;
      }
    }
    size = lo - 2;
    font(x, size);
    while (size > 12 && Math.max(...lines.map(width)) > max) font(x, --size);
  }
  const h = size * 1.12;
  const y = cy - ((lines.length - 1) * h) / 2 + size * 0.3;
  lines.forEach((t, k) => x.fillText(t, cx, y + k * h));
}

function qrMatrix(payload: string) {
  const q = qrcode(0, "M");
  q.addData(payload, "Byte");
  q.make();
  return q;
}

/** باركود الدخول كصورة SVG مضمّنة، بهامش أبيض كافٍ للقراءة. */
export function qrDataUrl(payload: string): string {
  const q = qrMatrix(payload);
  const n = q.getModuleCount();
  let d = "";
  for (let r = 0; r < n; r++) for (let c = 0; c < n; c++) if (q.isDark(r, c)) d += `M${c + 4} ${r + 4}h1v1h-1z`;
  const s = n + 8;
  return `data:image/svg+xml,${encodeURIComponent(
    `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${s} ${s}" shape-rendering="crispEdges"><path fill="#fff" d="M0 0h${s}v${s}H0z"/><path fill="#3a1c30" d="${d}"/></svg>`,
  )}`;
}

export async function drawInvitation(guest: GuestInvitation): Promise<Blob> {
  const [img] = await Promise.all([loadImage(INVITE_IMAGE), loadFonts(guest.full_name)]);
  const [c, x] = canvas(1080, 1920);
  x.drawImage(img, 0, 0, 1080, 1920);
  putName(x, guest.full_name, 541.5, 580.5, 433, 43, 27);
  return toJpeg(c);
}

/** بيانات البطاقة: القاعة أو جلسة. */
export interface EntryPass {
  title: string;
  subtitle: string;
  qr: string | null;
  /** متى يعمل الباركود، للصورة المحمّلة. */
  activation: string;
  time: string;
  place: string | null;
}

export const hallPass = (guest: GuestInvitation, event: GuestEvent): EntryPass => ({
  title: EVENT_NAME,
  subtitle: EVENT_SUBTITLE,
  qr: guest.qr_payload,
  activation: event.checkin_opens_at ? `يتفعّل ${fullDateLabel(event.checkin_opens_at)}، الساعة ${longTime(event.checkin_opens_at)}` : "",
  time: timeRange(event.start_at, event.end_at),
  place: event.venue_name,
});

export async function drawEntryCard(guest: GuestInvitation, event: GuestEvent, pass: EntryPass): Promise<Blob> {
  const [top] = await Promise.all([loadImage(TOP_IMAGE), loadFonts(guest.full_name)]);
  const [c, x] = canvas(1080, 1980);
  const left = 60, width = 960, cut1 = 640, cut2 = 1390, bottom = 1920;

  const bg = x.createLinearGradient(0, 0, 0, 1980);
  bg.addColorStop(0, "#f1e9e2");
  bg.addColorStop(1, "#d9c6b8");
  x.fillStyle = bg;
  x.fillRect(0, 0, 1080, 1980);

  const ticket = new Path2D();
  ticket.roundRect(left, 60, width, bottom - 60, 64);
  x.save();
  x.shadowColor = "#57384a40";
  x.shadowBlur = 44;
  x.shadowOffsetY = 20;
  x.fillStyle = "#fff";
  x.fill(ticket);
  x.restore();

  x.save();
  x.beginPath();
  x.rect(left, 60, width, bottom - 60);
  x.clip();
  x.fillStyle = bg;
  for (const y of [cut1, cut2])
    for (const cx of [left, left + width]) {
      x.beginPath();
      x.arc(cx, y, 34, 0, 7);
      x.fill();
    }
  x.restore();

  x.save();
  x.beginPath();
  x.roundRect(90, 90, 900, 337.5, 44);
  x.clip();
  x.drawImage(top, 90, 90, 900, 337.5);
  x.fillStyle = "#fecb67";
  x.translate(810, 90);
  x.fill(new Path2D(VIP_SHAPE));
  x.translate(-810, -90);
  x.fillStyle = "#3a1c30";
  x.textAlign = "center";
  font(x, 45);
  x.fillText("VIP", 907, 145);
  x.restore();
  putName(x, guest.full_name, 540.5, 90 + (580.5 - 340) * 1.125, 487, 50, 31);

  x.textAlign = "center";
  x.fillStyle = "#85586f";
  let titleSize = 66;
  font(x, titleSize);
  while (titleSize > 30 && x.measureText(pass.title).width > 860) font(x, --titleSize);
  x.fillText(pass.title, 540, 520, 860);
  x.fillStyle = "#6b5c64";
  font(x, 35, false);
  x.fillText(pass.subtitle, 540, 580, 860);

  x.strokeStyle = "#d9c6b8";
  x.lineWidth = 5;
  x.setLineDash([18, 14]);
  for (const y of [cut1, cut2]) {
    x.beginPath();
    x.moveTo(126, y);
    x.lineTo(954, y);
    x.stroke();
  }
  x.setLineDash([]);

  if (pass.qr) {
    // مربعات بعدد صحيح من البكسلات حتى يبقى الباركود حادًا وسهل القراءة
    const q = qrMatrix(pass.qr);
    const n = q.getModuleCount();
    const cell = Math.floor(500 / n);
    const size = cell * n;
    const x0 = Math.round(540 - size / 2);
    const y0 = Math.round(930 - size / 2);
    x.fillStyle = "#3a1c30";
    for (let r = 0; r < n; r++) for (let k = 0; k < n; k++) if (q.isDark(r, k)) x.fillRect(x0 + k * cell, y0 + r * cell, cell, cell);
  }

  if (pass.activation) {
    x.fillStyle = "#f6f1ee";
    x.beginPath();
    x.roundRect(130, 1240, 820, 100, 32);
    x.fill();
    x.fillStyle = "#85586f";
    font(x, 35);
    x.fillText(pass.activation, 540, 1302);
  }

  const field = (label: string, value: string, X: number, y: number, max: number, ltr = false) => {
    x.textAlign = "right";
    x.fillStyle = "#6b5c64";
    font(x, 31, false);
    x.fillText(label, X, y);
    x.fillStyle = "#3a1c30";
    let size = 40;
    font(x, size);
    while (size > 20 && x.measureText(value).width > max) font(x, --size);
    if (ltr) x.direction = "ltr";
    x.fillText(value, X, y + 54);
    x.direction = "rtl";
  };
  field("الاسم", guest.full_name, 950, 1460, 820);
  if (guest.phone_masked) field("رقم الجوال", guest.phone_masked, 950, 1600, 390, true);
  field("الموعد", fullDateLabel(event.start_at), 510, 1600, 390);
  field("الوقت", pass.time, 950, 1740, 390);
  if (pass.place) field("المكان", pass.place, 510, 1740, 390);
  return toJpeg(c);
}

/** صفحة A4 بالعرض بدقة 300 نقطة في البوصة. الرسم بمقاس النموذج 1600×1130 ثم يُكبّر. */
const PAGE_W = 3508;
const PAGE_H = 2480;

/** الشهادة بشكل النموذج. النصوص من الخادم، ولا تُرسم إلا بعد أن يصدرها. */
async function drawCertificate(cert: Certificate): Promise<Blob> {
  const [top] = await Promise.all([loadImage(TOP_IMAGE), loadFonts(cert.full_name)]);
  const [c, x] = canvas(PAGE_W, PAGE_H);
  x.scale(PAGE_W / 1600, PAGE_H / 1130);
  x.fillStyle = "#fff";
  x.fillRect(0, 0, 1600, 1130);
  x.drawImage(top, 0, 0, 800, 38, 0, 0, 1600, 76);
  x.fillStyle = "#85586f";
  x.fillRect(0, 1090, 1600, 40);
  x.strokeStyle = "#d0b9a8";
  x.lineWidth = 4;
  x.strokeRect(50, 160, 1500, 890);
  x.textAlign = "center";
  // يصغر النص حتى يبقى داخل الإطار مهما طال
  const line = (text: string, y: number, size: number, color: string, bold: boolean, min = size, max = 1300) => {
    x.fillStyle = color;
    font(x, size, bold);
    while (size > min && x.measureText(text).width > max) font(x, --size, bold);
    x.fillText(text, 800, y, max);
  };
  line(cert.heading, 310, 84, "#85586f", true, 50);
  line(cert.intro, 430, 40, "#3d3238", false);
  line(cert.full_name, 545, 76, "#3a1c30", true, 30);
  line(cert.statement, 655, 40, "#3d3238", false, 24, 1400);
  line(cert.subtitle, 725, 40, "#3d3238", false, 24, 1400);
  line(cert.date_line, 820, 40, "#3d3238", false, 24);
  if (cert.is_sample) line("نموذج تجريبي غير معتمد", 960, 32, "#a3202c", true);
  return toJpeg(c);
}

/** الشهادة للعرض وملف PDF معًا. كل شيء داخل الجهاز، ولا يُرسل الاسم إلى أي خدمة. */
export async function certificateFile(cert: Certificate): Promise<{ image: Blob; pdf: File }> {
  const image = await drawCertificate(cert);
  const pdf = jpegToPdf(new Uint8Array(await image.arrayBuffer()), PAGE_W, PAGE_H, `شهادة - ${cert.full_name}`);
  return { image, pdf: new File([pdf], cardFileName(`شهادة ${cert.session || EVENT_NAME}`, cert.full_name, "pdf"), { type: "application/pdf" }) };
}

const fileSafe = (v: string) => v.replace(/[\\/:*?"<>|.]/g, " ").replace(/\s+/g, " ").trim();
export const cardFileName = (prefix: string, name: string, type = "jpg") => `${fileSafe(prefix)} - ${fileSafe(name)}.${type}`;
