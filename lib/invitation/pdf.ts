/** ملف PDF من صفحة واحدة A4 بالعرض، تملؤها صورة JPEG. يُكتب داخل المتصفح دون مكتبة أو خدمة خارجية. */
export function jpegToPdf(jpeg: Uint8Array, width: number, height: number, title: string): Blob {
  const encoder = new TextEncoder();
  const parts: BlobPart[] = [];
  const offsets: number[] = [];
  let size = 0;
  const put = (data: string | Uint8Array) => {
    const bytes = typeof data === "string" ? encoder.encode(data) : data;
    parts.push(bytes as BlobPart);
    size += bytes.length;
  };
  const object = (id: number, ...body: (string | Uint8Array)[]) => {
    offsets[id] = size;
    put(`${id} 0 obj\n`);
    body.forEach(put);
    put("\nendobj\n");
  };
  const draw = "q 841.89 0 0 595.28 0 0 cm /I Do Q";
  const hexTitle = `FEFF${Array.from({ length: title.length }, (_, i) => title.charCodeAt(i).toString(16).padStart(4, "0")).join("")}`;

  put("%PDF-1.4\n");
  object(1, "<</Type/Catalog/Pages 2 0 R/Lang(ar)>>");
  object(2, "<</Type/Pages/Kids[3 0 R]/Count 1>>");
  object(3, "<</Type/Page/Parent 2 0 R/MediaBox[0 0 841.89 595.28]/Resources<</XObject<</I 4 0 R>>>>/Contents 5 0 R>>");
  object(4, `<</Type/XObject/Subtype/Image/Width ${width}/Height ${height}/ColorSpace/DeviceRGB/BitsPerComponent 8/Filter/DCTDecode/Length ${jpeg.length}>>\nstream\n`, jpeg, "\nendstream");
  object(5, `<</Length ${draw.length}>>\nstream\n${draw}\nendstream`);
  object(6, `<</Title<${hexTitle}>>>`);

  const start = size;
  put(`xref\n0 7\n0000000000 65535 f \n${offsets.slice(1).map((o) => `${String(o).padStart(10, "0")} 00000 n \n`).join("")}`);
  put(`trailer\n<</Size 7/Root 1 0 R/Info 6 0 R>>\nstartxref\n${start}\n%%EOF`);
  return new Blob(parts, { type: "application/pdf" });
}
