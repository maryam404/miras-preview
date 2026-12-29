# Miras Staging Website

نسخة تجريبية مستقلة لمعاينة موقع **مراس أثر الموسم** قبل اعتماده رسميًا.

- رابط المعاينة: https://maryam404.github.io/miras-preview/
- المستودع الرسمي `miras-athar-season` غير مرتبط بهذا المستودع ولا يتأثر به.
- هذه النسخة للواجهة والمعاينة فقط: التسجيل والإحصائيات وقاعدة بيانات الإنتاج **معطّلة بالكامل**، ولا تحتوي على أي مفاتيح أو بيانات شخصية.
- التخزين المحلي معزول ببادئة `MIRAS_PREVIEW_`، وService Worker يعمل ضمن نطاق `/miras-preview/` فقط وبأسماء كاش مستقلة.
- `supabase/migrations` و`supabase/tests` هنا لاختبارات قاعدة البيانات المؤقتة فقط؛ لا يتصل الموقع بأي مشروع Supabase.

## اختبارات قاعدة البيانات (يدوية)

ملف `.github/workflows/db-tests.yml` يعمل يدويًا فقط عبر `workflow_dispatch`، ويشغّل قاعدة Supabase محلية مؤقتة داخل Docker الخاص بمشغّل GitHub Actions المجاني ثم يشغّل الاختبارات الخمسة (بما فيها اختبار التزامن بجلستين) ويتوقف دون أي اتصال بخدمات الإنتاج.

## التطوير المحلي

```bash
npm install
npm run dev
```

للبناء مثل المعاينة:

```bash
PAGES_BASE_PATH=/miras-preview NEXT_PUBLIC_MIRAS_PREVIEW=1 npm run build
```
