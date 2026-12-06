# ApexAgent · وێب

ئەم بەشە وێبسایتێکە کە هەمان موتۆری ئەجێنتی تێدایە — بەڵام لە وێبگەڕدا کار دەکات،
نەک لە ئایپێدا کە پێویستی بە واژووکردن و دامەزراندن هەیە.

```
web/
├── core/                 موتۆری ئەجێنت (بێ هیچ وابەستەیی بە UI)
│   ├── engine.py         لووپی plan-and-execute، بودجە، approval
│   ├── llm.py            OpenAI / Anthropic / Gemini / DeepSeek
│   ├── tools.py          ئامرازەکان
│   ├── memory.py         بیرەوەری SQLite
│   ├── events.py         ستڕیمی SSE
│   └── types.py          جۆرەکانی پەیوەندی
├── app/
│   ├── main.py           FastAPI: ڕووتەکان + SSE
│   ├── templates/        index.html
│   └── static/           css + js (بێ build step)
├── tests/                ٨ تاقیکردنەوە
├── Dockerfile
├── docker-compose.yml
└── requirements.txt
```

---

## ١ · دەستپێکردن

```bash
cd web
pip install -r requirements.txt
cd app
uvicorn main:app --host 0.0.0.0 --port 8080
```

بکەوە `http://localhost:8080`، پاشان **Settings → API key** دابنێ.

**کلیلی API لە وێبگەڕەکەتدا دەمێنێتەوە** (`localStorage`). هیچ کات ناگوازرێتەوە بۆ
دیسکی سێرڤەر و هیچ کات نالۆگ دەکرێت. سێرڤەر بێ دۆخە بەرامبەر بە credentials.

---

## ٢ · Docker (بۆ بەرهەمهێنان)

```bash
cd web
export APEX_TOKEN=$(openssl rand -hex 24)
docker compose up -d --build
```

ئەمە **دوو** خزمەتگوزاری ڕادەگرێت:

| خزمەتگوزاری | ناوەندی | کار |
|---|---|---|
| `web` | `:8080` | ڕووکار + ئەجێنت |
| `backend` | ناوخۆیی | جێبەجێکردنی کۆد، وێبگەڕ، PDF |

`backend` ئارەزوومەندانەیە. بەبێ ئەو ئەجێنت هێشتا کار دەکات — گەڕان و دروستکردنی
فایل کار دەکەن، و ئامرازەکانی تر **بە ڕاستی دەڵێن** کە نەماون، نەک درۆ بکەن.

---

## ٣ · ئەم ئامرازانە چی دەکەن

| ئامراز | پێویستی بە backend | کار |
|---|---|---|
| `web_search` | نەخێر (Tavily/Serper باشترە) | گەڕانی زیندوو لەگەڵ ناوەڕۆکی دەرهێنراو |
| `fetch_url` | نەخێر | خوێندنەوەی لاپەڕەیەک وەک markdown |
| `create_file` | نەخێر | دروستکردنی فایلی ڕاستەقینە (md, csv, json, html…) |
| `make_archive` | نەخێر | پێکهاتنی `.zip` |
| `estimate_cost` | نەخێر | خەمڵاندنی token و نرخی پیش از جێبەجێکردن |
| `run_python` | **بەڵێ** | جێبەجێکردنی Python/Node/Bash لە sandbox |
| `browse` | **بەڵێ** | وێبگەڕی headless: کلیک، فۆرم، وێنەی شاشە |

---

## ٤ · چۆن لووپەکە کار دەکات

```
بەکارهێنەر دەنووسێت
      ↓
  turn.start
      ↓
  ┌──────────────────────────────────────┐
  │  مۆدێل → ئامراز؟                     │
  │    بەڵێ → جێبەجێکردن → ئەنجام → گەڕانەوە │  (≤ ١٢ جار)
  │    نەخێر → وەڵام                       │
  └──────────────────────────────────────┘
      ↓
  turn.finish   ← هەمیشە دێت، تەنانەت لە هەڵەشدا
```

**سێ سنوور** هەن بۆ ئەوەی مۆدێلێکی سەرلێشێواو بێسنوور پارە بەفیڕۆ نەدات:

| سنوور | بەها |
|---|---|
| `MAX_STEPS` | ١٢ گەڕ |
| `WALL_CLOCK_SECONDS` | ٦٠٠ چرکە |
| `APPROVAL_TIMEOUT` | ٣٠٠ چرکە |

---

## ٥ · Approval — دەرگای مرۆڤ

ئامرازەکانی `browse` (و هەر ئامرازێکی `mutating=True`) **دەوەستن** و داوای
مۆڵەت دەکەن. شیتێک لە خوارەوە دەردەکەوێت:

```
┌─────────────────────────────────────┐
│  Permission needed                  │
│  Open a website and interact with it│
│  ┌─────────────────────────────────┐│
│  │ { "url": "https://…",           ││
│  │   "actions": [...] }            ││
│  └─────────────────────────────────┘│
│  This can change something outside  │
│  the app. Read it before approving. │
│           [ Deny ]  [ Approve ]     │
└─────────────────────────────────────┘
```

ئەگەر ڕەت بکەیتەوە، ئەجێنت **هەوڵی دووبارە نادات** — ئەنجامی ڕەتکردنەوە دەگەڕێتەوە
بۆ مۆدێل، کە دەبێت ڕێگایەکی تر بدۆزێتەوە. ئەمە بە ئەنقەستە: `deny` واتە "نا"،
نەک "دووبارە پرسیار بکە".

`Auto-approve` لە خوارەوەی composer هەیە، بەڵام **بە شێوەی سەرەکی ئۆفە**.

---

## ٦ · Kurdish (Sorani) و RTL

ناوەڕۆکی کوردی بە شێوەیەکی خۆکار دەناسرێتەوە:

```js
ApexMarkdown.isRTL('سڵاو چۆنی')   // → true
ApexMarkdown.isRTL('hello there') // → false
```

هەر بڵاوەیەک `dir` ی تایبەتی خۆی هەیە. ناوەڕۆکی لاتینی (کۆد، ناونیشان، خشتە، URL)
**هەرگیز** ناگۆڕێت:

```css
.bubble pre, .bubble code, .bubble table, .bubble .url {
  direction: ltr;
  unicode-bidi: isolate;
}
```

`unicode-bidi: isolate` ئەوەیە کە ڕێگری دەکات URL ـێکی ئینگلیزی لە ناو ڕستەیەکی
کوردیدا بە پێچەوانە ببینرێت.

---

## ٧ · بیناکردن و بڵاوکردنەوە

```bash
# Fly.io
fly launch --dockerfile web/Dockerfile
fly secrets set APEX_TOKEN=… APEX_BACKEND_URL=… APEX_BACKEND_TOKEN=…

# Railway / Render / Cloud Run
# → Dockerfile path: web/Dockerfile, port 8080
```

بۆ VPS ی سادە لەگەڵ Caddy:

```caddy
apex.example.com {
    reverse_proxy 127.0.0.1:8080
    # SSE پێویستی بە نەبوونی buffer هەیە
    flush_interval -1
}
```

`flush_interval -1` گرنگە — بەبێ ئەو Caddy وەڵامەکان کۆدەکاتەوە و ستڕیمەکە
دەوەستێت تا کۆتایی.

---

## ٨ · تاقیکردنەوە

```bash
cd web
python -m pytest tests -q     # ٨ تاقیکردنەوە، ~٠.١ چرکە
```

ئەمانە موتۆرەکە بە مۆدێلێکی ساختە تاقی دەکەنەوە — هیچ پەیوەندییەکی تۆڕ نییە:

| تاقیکردنەوە | گرێبەست |
|---|---|
| `test_tool_call_is_executed_and_fed_back` | ئەنجامی ئامراز دەگەڕێتەوە بۆ مۆدێل |
| `test_turn_finish_survives_provider_failure` | `turn.finish` هەرگیز لەدەست ناچێت |
| `test_denied_approval_is_reported_not_retried` | ڕەتکردنەوە = ئامراز ناگونجێت |
| `test_step_cap_stops_a_model_that_never_answers` | سنووری ١٢ گەڕ |
| `test_missing_key_is_refused_before_any_network_call` | بێ کلیل = بێ داواکاری |
| `test_unknown_tool_is_a_result_not_a_crash` | ئامرازی نەناسراو هەڵنادات |
| `test_memory_survives_and_is_recalled` | بیرەوەری بەردەوامە |
| `test_vault_path_traversal_is_blocked` | `..` ناتوانێت دەربچێت |

---

## ٩ · ئەوەی ئەم وێبسایتە **ناکات**

بۆ ڕاستگۆیی:

- **ئەپی iOS ناگۆڕێت.** ئەو کۆدە لابراوە. ئەمە جێگرەوەیەکی تەواوە بۆ ئایپەکە، بەڵام
  لە وێبگەڕدا کار دەکات — نەک لەسەر ئایپاد وەک ئایپێکی دامەزراو.
- **دەنگ و ڤیدیۆ چارەسەر ناکات** وەک ئایپەکە (کە Whisper و Gemini File API ی هەبوو).
  ئەگەر پێویستت پێیەتی، `backend/` بەکاربهێنە — `/tools/media/probe` هەیە.
- **GitHub push ناکات** بە شێوەی خۆکار. `backend/` دەتوانێت، بەڵام ئەم وێبسایتە
  ئێستا دەرگاکەی نەکردووە. بۆ زۆرکردنی: ئامرازێکی نوێ لە `core/tools.py` بە
  `@tool(...)`.
