# WDMCH Installer Locales

Each `<code>.json` file in this directory defines a UI language for **WDMCH Installer**.

- `en.json` is the reference translation.
- Any missing keys in custom community files automatically fall back to English so the app never shows raw keys.
- Run `npm run check-locales` from `gui/` to validate all translation files and `{placeholder}` variables.

See [../../docs/TRANSLATIONS.md](../../docs/TRANSLATIONS.md) for the complete translator guide.
