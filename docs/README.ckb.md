# ApexAgent — ڕێبەری کوردی

<!--
  This document is written in Kurdish Sorani (ckb) with English terms kept in
  Latin script, which is how Kurdish technical writing actually looks. The app
  UI follows the same rule: Kurdish prose, LTR-isolated code and identifiers.
-->

**ApexAgent** ئاژەنتێکی زیرەکی سەربەخۆیە بۆ iPhone و iPad. ئەو تەنها وەڵام ناداتەوە — کار دەکات: دەگەڕێت لە وێب، وێبگەڕێک بەڕاستی بەکاردەهێنێت، کۆد دەنووسێت و جێبەجێی دەکات، ٣٠ وێنە و ١٥ ڤیدیۆ و ١٠ فایل پێکەوە شیکار دەکات، فایلی **PDF / DOCX / XLSX / PPTX / ZIP**ی ڕاستەقینە دروست دەکات، و لە ڕێگەی GitHub Actions ـەوە فایلی `.ipa` بۆت دروست دەکات.

هەموو کلیدەکان لە **Keychain** ی iOS دا دەمێننەوە — هیچ ڕاژەیەکی ناوەند نییە، هیچ Analytics نییە، هیچ داتایەک بۆ لای ئێمە ناڕوات.

---

## ⬇️ داگرتنی فایلی ئامادە

**لینکی ڕاستەوخۆ:**

```
https://github.com/jsjsnsnshsjsjsn/konkan-proxy/releases/download/ipa-latest/ApexAgent-unsigned.ipa
```

یان لەم لاپەڕەیە: [https://github.com/jsjsnsnshsjsjsn/konkan-proxy/releases/tag/ipa-latest](https://github.com/jsjsnsnshsjsjsn/konkan-proxy/releases/tag/ipa-latest)

| | |
|---|---|
| قەبارە | ١.٥ مێگابایت |
| جۆر | `.ipa`ی بێ‌واژوو (unsigned) |
| هەژماری Apple | **پێویست ناکات** (بۆ TrollStore) |
| وەشان | iOS 17+ · iPhone و iPad |

> ئەم فایلە لە هەر build ـێکی سەرکەوتووی `main` خۆکار نوێ دەکرێتەوە.
> پێش بڵاوکردنەوە، `deploy/ipa-shim.py` پێکهاتەکەی پشکنیوە: تەنها `Payload/`، plist ـی XML، مۆدی execute.

**چۆن دایبمەزرێنم؟** [بەشی ٤](#٤-دامەزراندن-لەسەر-ئامێر) ببینە.

---

## ناوەڕۆک

1. [پێش ئەوەی دەست پێ بکەیت](#١-پێش-ئەوەی-دەست-پێ-بکەیت)
2. [دروستکردنی پڕۆژە](#٢-دروستکردنی-پڕۆژە)
3. [دروستکردنی فایلی ipa](#٣-دروستکردنی-فایلی-ipa)
4. [دامەزراندن لەسەر ئامێر](#٤-دامەزراندن-لەسەر-ئامێر)
5. [ڕێکخستنی کلیدەکان](#٥-ڕێکخستنی-کلیدەکان)
6. [ڕاژەی خۆت (Backend)](#٦-ڕاژەی-خۆت-backend)
7. [بەکارهێنانی ڕۆژانە](#٧-بەکارهێنانی-ڕۆژانە)
8. [کێشە باوەکان](#٨-کێشە-باوەکان)
9. [پرسیارە باوەکان](#٩-پرسیارە-باومەکان)

---

## ١. پێش ئەوەی دەست پێ بکەیت

| پێویست | بۆ چی |
|---|---|
| Mac + **Xcode 16** یان نوێتر | بۆ دروستکردنی ئەپ |
| iOS 17 یان نوێتر لەسەر iPhone/iPad | سیستەمی کەمترین |
| هەژماری Apple (بەخۆڕایییش دەکرێت) | بۆ دامەزراندن لەسەر ئامێری خۆت |
| کلیدێکی AI (Anthropic، OpenAI، Gemini یان DeepSeek) | بۆ ئەوەی ئاژەنت بیر بکاتەوە |

> **گرنگ:** بۆ دروستکردنی `.ipa`ی بێ‌واژوو (unsigned) پێویستت بە هەژماری پارەداری Apple **نییە**. ئەو فایلە بە TrollStore، AltStore، Sideloadly یان ESign دەکرێت دابمەزرێت.

---

## ٢. دروستکردنی پڕۆژە

```bash
git clone <ناونیشانی-ڕیپۆ> ApexAgent
cd ApexAgent
./scripts/bootstrap.sh
```

ئەم سکریپتە:
* دەبینێت Xcode هەیە یان نا،
* ئەگەر `xcodegen` نەبێت بە Homebrew دایدەمەزرێنێت،
* فایلی `ApexAgent.xcodeproj` دروست دەکات لە `project.yml`ـەوە،
* پڕۆژەکە لە Xcodeدا دەکاتەوە.

لە Xcode دا سێ شت ئەنجام بدە:

1. **ApexAgent** هەڵبژێرە → *Signing & Capabilities* → تیمی خۆت هەڵبژێرە.
2. هەمان کار بۆ **ApexAgentShare** و **ApexAgentWidget** بکە.
3. دڵنیابە هەر سێ Target ـەکە App Group ی `group.com.apexagent.app`یان هەیە (لە فایلەکانی entitlements دا نووسراوە، تەنها پێویستە Xcode تیمەکەت ببینێت).

دواتر ئامێرەکەت هەڵبژێرە و **⌘R** دابگرە.

---

## ٣. دروستکردنی فایلی ipa

### ڕێگای یەکەم — GitHub Actions (پێویست بە Mac ناکات)

```bash
gh repo create ApexAgent --private --source=. --push
gh workflow run build-ipa.yml
gh run watch
gh run download --name ApexAgent-unsigned-ipa
```

ئەنجام: `ApexAgent-unsigned.ipa` لە ناو `ApexAgent-unsigned-ipa.zip` دا.

پرۆسێس سێ قۆناغی هەیە:

| قۆناغ | چی دەکات |
|---|---|
| `preflight` | هەموو فایلە Swift ـەکان دەپارسیت، پەیوەندی نێوان فایلەکان دەپشکنێت (٣٠ چرکە) |
| `unsigned-ipa` | XcodeGen دادەمەزرێنێت، پڕۆژە دروست دەکات، بە `CODE_SIGNING_ALLOWED=NO` archive دەکات، پاشان `.ipa` دروست دەکات و **پشکنینی دەکات** |
| `signed-ipa` | تەنها ئەگەر `ENABLE_SIGNED_BUILD=true` بێت — بە سێرتیفیکەیتی خۆت |

سکریپتی `deploy/ipa-shim.py` ئەو شتەیە کە `.ipa`ـەکە بەڕاستی **دامەزراندنی‌پێدەکرێت**:
* هەموو `Info.plist` لە binary بۆ XML دەگۆڕێت،
* مۆدی execute ی باینەرییەکان دەگەڕێنێتەوە،
* تەنها `Payload/` دەهێڵێتەوە لە ڕەگی ئارشیف،
* دواتر ئارشیفەکە دەکاتەوە و دڵنیا دەبێتەوە کە پێکهاتەکە ڕاستە.

### ڕێگای دووەم — لەسەر Mac ی خۆت

```bash
xcodegen generate --spec project.yml
xcodebuild -project ApexAgent.xcodeproj -scheme ApexAgent \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -archivePath build/App.xcarchive \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" archive

APP=$(find build/App.xcarchive/Products/Applications -maxdepth 1 -name '*.app' | head -n1)
python3 deploy/ipa-shim.py --app "$APP" --out dist/ApexAgent-unsigned.ipa
```

---

## ٤. دامەزراندن لەسەر ئامێر

| شێواز | هەژمار | تێبینی |
|---|---|---|
| **TrollStore** | پێویست ناکات | `.ipa`ی بێ‌واژوو ڕاستەوخۆ دادەمەزرێت؛ بەسەرناچێت |
| **AltStore** | Apple ID ی بەخۆڕایی | هەر ٧ ڕۆژ جارێک نوێ دەکرێتەوە |
| **Sideloadly** | Apple ID ی بەخۆڕایی | لە ڕێگەی USB ـەوە |
| **ESign / Feather** | سێرتیفیکەیت لەسەر ئامێر | هەموو کارەکە لەسەر ئامێرەکە |

> بە هەژماری بەخۆڕایی، **Live Activity** و **Push Notification** بە تەواوی کار ناکەن. Notification ی ناوخۆیی و کارکردن لە پاشبنەما هەر کار دەکەن. هەژماری پارەدار ئەم سنوورانە لادەبات.

---

## ٥. ڕێکخستنی کلیدەکان

هەموو شتێک لە **Settings** دا ڕێک دەخرێت. هیچ کلیدێک بە زۆر پێویست نییە — ئەپەکە دەزانێت چی نەبێت و پێت دەڵێت.

### دابینکەرانی AI — *Settings → AI Providers*

| دابینکەر | شێوەی کلید | تێبینی |
|---|---|---|
| Anthropic Claude | `sk-ant-…` | بنەڕەت؛ باشترین لە بەکارهێنانی ئامرازەکان |
| OpenAI | `sk-…` | GPT-5، پاڵپشتی PDF |
| Google Gemini | `AIza…` | پێویستە بۆ ڤیدیۆی گەورەتر لە ٢٠ مێگابایت |
| DeepSeek | `sk-…` | هەرزانترین |
| Custom | هەر شتێک | هەر خاڵێکی OpenAI-compatible (OpenRouter، Groq، LM Studio …) |

کاتێک کلیدێک دەنووسیت، دوگمەی **Save & verify** دابگرە — ئەپەکە بەڕاستی پەیوەندی دەکات و دڵنیا دەبێتەوە کە کلیدەکە کار دەکات، پێش ئەوەی لە شاشەکە دەربچیت.

### ئامرازەکان — *Settings → Tools*

| کلید | چی دەکاتەوە |
|---|---|
| GitHub PAT | `github_ipa_factory` — دروستکردنی `.ipa` لە ڕێپۆکەتەوە |
| Tavily / Serper / Exa | `web_search_deep` بە ناوەڕۆکی ڕاستەقینەی لاپەڕەکان |
| E2B | `execute_code` لە Linux ی ڕاستەقینە |
| Browserbase | `browser_automate` بە وێنەی زیندوو |
| Gemini | ڕێگای ڤیدیۆ بۆ باچی میدیا |

---

## ٦. ڕاژەی خۆت (Backend)

ئەگەر نەتەوێت پشت بە Tavily/E2B ببەستێت، دەتوانیت ڕاژەی خۆت بەکاربهێنیت:

```bash
cd backend
export APEX_TOKEN="$(openssl rand -hex 24)"
docker compose up --build
```

پاشان لە *Settings → Self-Hosted Backend* ناونیشان و توکنەکە دابنێ.

ڕاژەکە ئەم توانایانە دەدات: گەڕان، کۆدی sandbox (Python/Node/Bash)، وێبگەڕی Playwright، دەرهێنانی دەق لە PDF/DOCX/PPTX/XLSX، دروستکردنی PDF، و شیکردنەوەی ڤیدیۆ بە FFmpeg.

> **ئاگاداری:** ڕاژەکە بەبێ `APEX_TOKEN` **دەست پێ ناکات**. ئەمە بە مەبەستە: سێرڤەرێکی کراوە کە کۆد جێبەجێ دەکات، مەترسییەکی گەورەیە.

---

## ٧. بەکارهێنانی ڕۆژانە

### شاشەی سەرەکی

* **Chat** — لێرە پرسیار دەنووسیت. ئاژەنت پلانێک دروست دەکات، پاشان هەنگاو بە هەنگاو کار دەکات.
* **Workspace** — چوار تابی زیندوو:
  * `[Chat]` — گفتوگۆ
  * `[Live Terminal & Code]` — کۆدی جێبەجێکراو و دەرئەنجام
  * `[Live Browser View]` — وێنەی زیندووی وێبگەڕ
  * `[Files & Artifacts]` — ئەو فایلانەی دروستکراون
* **Files** — هەموو فایلە دروستکراوەکان؛ بە QuickLook دەیبینیت و بە Share دەینێریت.
* **Settings** — هەموو ڕێکخستنەکان.

### پەسەندکردن (Approve / Deny)

پێش هەر کارێکی مەترسیدار — وەک push بۆ `main`، ناردنی فۆرم، دروستکردنی ڕیپۆی گشتی — شاشەیەک دێت و **بە وردی** نیشانت دەدات چی دەکرێت. ئەگەر ڕەتی بکەیتەوە، ئاژەنت هەرگیز دووبارە هەوڵ نادات.

### زمان

لە *Settings → Language* دەتوانیت لە نێوان **کوردی (سۆرانی، ڕاست بۆ چەپ)** و **English (LTR)** بگۆڕیت. ئاراستەی هەموو شاشەکە یەکسەر دەگۆڕێت. بلۆکەکانی کۆد هەرگیز ناگۆڕێن — کۆد هەمیشە LTR ـە.

### دەنگ

* مایکرۆفۆن لە composer ـەکە: قسە بکە، دەق دەبێت.
* ئاژەنت دەتوانێت وەڵام بخوێنێتەوە.

---

## ٨. کێشە باوەکان

| کێشە | چارەسەر |
|---|---|
| `App Group … is not available` | بۆ هەر سێ Target، *Signing & Capabilities* → App Groups → گروپەکە تیک بکە، پاشان ئەپەکە لە نوێوە دابمەزرێنە. |
| `No API key configured` | Settings → AI Providers → کلید بنووسە → **Save & verify**. |
| `Model "…" is not available on this key` | لە *Model Router* مۆدێلێکی تر هەڵبژێرە کە کلیدەکەت پاڵپشتی دەکات. |
| Build لە CI شکست دەهێنێت — *No scheme found* | ئەمە واتە `.xcodeproj` دروست نەکراوە. دڵنیابە `xcodegen generate` ڕای کردووە. |
| `.ipa` دادەمەزرێت بەڵام دەست پێ ناکات | باینەرییەکە مۆدی execute ی نەماوە. `deploy/ipa-shim.py` چارەسەری دەکات. |
| `execute_code` دەڵێت sandbox نییە | کلیدی E2B دابنێ، یان `backend/` بڵاو بکەرەوە. |
| ڤیدیۆ تەنها بە keyframe شیکار دەکرێت | کلیدی Gemini دابنێ — ئەوکات ڤیدیۆی تەواو (تا ٢ گێگابایت) دەنێردرێت. |

---

## ٩. پرسیارە باوەکان

**ئایا داتاکانم بۆ لای کێ دەچن؟**
تەنها بۆ ئەو دابینکەرانەی کە خۆت کلیدت بۆیان داناوە. هیچ شتێکی تر نییە: نە Analytics، نە telemetry، نە ڕeklam.

**ئایا پێویستم بە هەژماری پارەداری Apple هەیە؟**
نەخێر. بۆ TrollStore هیچ پێویست نییە. بۆ AltStore/Sideloadly، هەژماری بەخۆڕایی بەسە (بەڵام هەر ٧ ڕۆژ جارێک نوێکردنەوە).

**ئایا لەسەر iPad کار دەکات؟**
بەڵێ. لەسەر iPad شێوازێکی تەواو جیاواز بەکاردێت: `NavigationSplitView` بە لیستی دانیشتنەکان لە لای ڕاست، نەک TabView ی مۆبایل.

**ئایا کۆدی ناوەوە دەتوانم بگۆڕم؟**
بەڵێ، MIT ـە. `project.yml` سەرچاوەی ڕاستییە؛ دوای زیادکردنی فایل `xcodegen generate` ڕابکە.

**چۆن دڵنیا بم کە کۆدەکە تێک نەچووە؟**
```bash
python tools/parse_swift.py      # هەموو فایلەکان دەپارسیت
python tools/audit_swift.py -v   # پەیوەندی نێوان فایلەکان دەپشکنێت
```

---

بۆ **English**، فایلی [README.md](README.md) ببینە.
