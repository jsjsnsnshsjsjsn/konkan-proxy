# Bilingual UI: Kurdish Sorani (RTL) + English (LTR)

Kurdish is a first-class UI language here, not a translation table bolted on at
the end. This document explains the rules the code follows so that new screens
stay correct.

---

## The core problem

Kurdish Sorani (ckb) is written right-to-left in a Perso-Arabic script, but a
Kurdish conversation is full of left-to-right runs:

```
فایلی report.pdf لە https://example.com/x دانەبەزێنە
```

Rendered naively, the browser's bidi algorithm moves the URL and the `.pdf`
extension into the wrong place, producing text that is *readable* but *wrong*. In a
chat where the user asks to download a file, that is a correctness bug.

---

## The four rules

### 1. Wrap LTR runs in Unicode isolates

`BidiText.isolate(_:)` detects Latin/digit runs inside RTL text and wraps them in
`U+2067 FIRST STRONG ISOLATE … U+2069 POP DIRECTIONAL ISOLATE`:

```swift
BidiText.isolate("فایلی report.pdf لە https://example.com/x دانەبەزێنە")
// …⁧report.pdf⁩…⁧https://example.com/x⁩…
```

Isolates are better than RLE/PDF overrides because they cannot leak: the effect
ends exactly at `U+2069` even if the string is truncated.

Pure-English strings pass through untouched (`isolate` is a no-op), so the English
mode never sees stray control characters.

### 2. Code is always LTR, in every language

```swift
MarkdownRenderer(markdown: block)
    .environment(\.layoutDirection, .leftToRight)
```

The same applies to inline code, tables, terminal output, file paths, JSON payloads,
and the approval sheet's "details" box. A Swift listing inside a Kurdish paragraph
must never mirror — mirrored brackets in code are a real bug, not a cosmetic one.

Code blocks additionally get `textAlignment = .left` and a monospaced font, because
`.environment(\.layoutDirection, .rightToLeft)` would also right-align them.

### 3. Direction is a property of the *content*, not the *app language*

`BidiText.paragraphDirection(for:)` picks a base direction per string based on the
dominant script. So:

* a Kurdish message in English mode still renders RTL (correct);
* an English message in Kurdish mode still renders LTR (correct);
* the composer flips live while typing (`composerDirection(draft:preferred:)`).

The app language only sets the *default* for empty input and the direction of
chrome (labels, navigation, sheets).

### 4. Numerals stay Western

`١٢٣` and `123` are both valid in Kurdish, but code, currency, and file sizes use
Western digits everywhere (`ByteCountFormatter`, `NumberFormatter` with
`locale: en_US_POSIX` for machine-readable values). This avoids a class of bug
where a parsed number silently fails because it used Arabic-Indic digits.

---

## Where it lives

| File | Responsibility |
|---|---|
| `ApexAgent/Core/BidiText.swift` | script detection, isolation, paragraph/composer direction, `frameAlignment` |
| `Shared/SharedUI.swift` | `Color(hex:)` + `Haptics` shared by app, extension, widget |
| `ApexAgent/App/L10n.swift` | every UI string, in both languages |
| `ApexAgent/Core/AppSettings.swift` | `appLanguage`, `layoutDirection`, `locale` |
| `ApexAgent/Features/Chat/MarkdownRenderer.swift` | per-block direction, code pinning |
| `ApexAgent/FileFactory/PDFDocumentRenderer.swift` | `baseWritingDirection = .rightToLeft` per paragraph |

---

## Adding a language

1. Add a case to `AppLanguage` in `L10n.swift` with `isRTL`, `localeIdentifier`,
   `displayName`.
2. Add the strings to `L10n`. Missing keys fail `tools/audit_swift.py`, so the
   build tells you exactly which ones.
3. If the script is RTL, add its Unicode ranges to `BidiText.containsRTLScript`.
4. Add a case to `BidiText.paragraphDirection` if the script needs a fallback.
5. Test the three mixed cases: `کوردی + English`, `English + کوردی`, and
   `کوردی + code`.

---

## Testing checklist

For any new screen, verify in **both** languages:

- [ ] a Kurdish message with a URL renders the URL in place
- [ ] a code block is left-aligned and unmirrored in Kurdish mode
- [ ] an English message in Kurdish mode is left-aligned
- [ ] the composer flips direction as you type
- [ ] tables keep column order `A | B | C` in RTL
- [ ] numbers, percentages and file sizes use Western digits
- [ ] the approval sheet's payload box is LTR even in Kurdish
- [ ] truncation never leaves a dangling isolate (use `isolate`, not manual RLE)

---

## Fonts

System fonts handle Sorani on iOS 17 (`SF Arabic` via the system font stack). The PDF
renderer requests, in order: `-apple-system`, `Helvetica Neue`, `Noto Sans Arabic`,
then a generic sans. Do not hard-code a single Arabic font — letter joining and
mark positioning differ between families and the system one is best on-device.
