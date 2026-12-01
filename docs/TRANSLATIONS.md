# Translating WDMCH Installer (Community Guide)

**WDMCH Installer** supports dynamic JSON-based translations so anyone can translate the app into a new language or refine an existing translation — **no programming skills or recompilation required**.

## Option 1 — Test a New Language Live Inside the App

1. Open **WDMCH Installer** and click **Translations** in the top bar.
2. Click **Export English Template (`en.json`)** and save it as `<code>.json` using an ISO language code (e.g. `es.json`, `fr.json`, `de.json`, `pt-BR.json`, `ru.json`).
3. Edit the file in any text editor (VS Code, Notepad++, etc.):
   - Update `_meta`:
     ```json
     "_meta": {
       "code": "es",
       "name": "Spanish",
       "nativeName": "Español",
       "authors": ["your-github-username"],
       "version": "1.0"
     }
     ```
   - Translate the values on the right side of `:`. **Do not translate the keys** on the left, and **keep `{placeholders}` intact** (such as `{author}`, `{gib}`, `{path}`, `{word}`).
   - Note on `step4.danger.confirmWord`: you may keep `"FORMAT"` or localize it (for example `"FORMATTA"` or `"FORMATEAR"`), as the confirmation box checks against the localized `confirmWord`.
4. Click **Open Custom Locales Folder** in the **Translations** window, copy your `<code>.json` file into that folder, and click **Reload Languages**.
5. Select your language from the top-right language selector to preview it live! Any key left untranslated falls back cleanly to English.

## Option 2 — Contribute Your Translation to GitHub (`galerio/WDMCH`)

1. Fork `https://github.com/galerio/WDMCH` and place your file at `gui/locales/<code>.json`.
2. Validate completeness and placeholder parity:
   ```bash
   cd gui
   npm run check-locales
   ```
3. Open a Pull Request — CI automatically verifies every translation file with `check-locales.mjs`, and your name/handle in `_meta.authors` will appear in the **Credits** and **Translations** dialogs!
