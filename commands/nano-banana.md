---
name: nano-banana
description: Make slide images (product-UI mockups, schematic visuals, icons) with Gemini's image model ("Nano Banana") called directly through Vertex AI with Phil's gcloud login, so Phil doesn't have to generate them by hand in the Gemini app. Covers the prompt-file format, the tested model name, the style that works for Phil, checking every image for misspellings and made-up names/IDs/dates, and fixing them. TRIGGER when a deck or doc needs a generated image or mockup, when Phil says "nano banana", "make the images", "generate this in Gemini", or "/nano-banana". SKIP for data charts (use dataviz and real numbers) and for real clinical images, which must never be generated or uploaded.
---

# nano-banana

Gemini's image model can be called from any machine where Phil's `gcloud` login works and the default
project has Vertex AI switched on. No API key and no Gemini app needed. Until 2026-12-15 every image
was made by hand in the Gemini app; this skill replaces that step.

The script is [`scripts/nano-banana/gen_image.py`](../scripts/nano-banana/gen_image.py) (standard
library only, run it with `python3 -I`).

## Before the first call

- `gcloud config get-value project` names the project the call bills to (or set `VERTEX_PROJECT`).
  Use Phil's covered research project; check the machine's `CLAUDE.md` or memory for which one.
- `gcloud auth application-default print-access-token` must print a token. If not, hand Phil
  `! gcloud auth application-default login`.
- Prompts must be synthetic. Never put real report text, patient details or real scans in a prompt
  or an edit request, even though the project is covered: the output goes on slides.

## Model facts (tested 2026-12-15)

- **`gemini-3-pro-image`** (Nano Banana Pro), location **`global`**. Spells correctly. About a
  minute per image. Default in the script.
- `gemini-2.5-flash-image` (older Nano Banana) also works but misspelled about six words on one
  landing-page mockup ("SYNTETIC", "pnemuonia"). Use only if Pro is unavailable.
- `-preview` names (e.g. `gemini-3-pro-image-preview`) return 404: retired.
- The `countTokens` endpoint returns 404 even for working models, so it can't tell you whether a
  model exists. Test with a real `generateContent` call (a 404 costs nothing).
- Pricing changes; check Vertex pricing before a large batch. A deck's worth (five to ten images
  plus fixes) has been well under a few dollars.

## Workflow

1. **Write a prompt file** next to the deck, e.g. `nano-banana-prompts-<topic>.md`:
   - one line `Shared style for every prompt (append it): *...*` (the script appends it to each slide)
   - a `## Slide N. <name>` section per image, optionally starting with `Suggested slide title: ...`,
     sections separated by `---`
   - talking points at the bottom are fine; the script ignores anything that isn't a slide section.
   A worked example (prompts file, image folder, deck script) is in Phil's VISTA memos folder,
   outside this repo; the `nano-banana-callable-via-vertex` memory has the path.
2. **Generate all slides in parallel**, straight into the deck's image folder:
   `for n in 1 2 3 4 5; do python3 -I gen_image.py gen prompts.md $n images/slide$n.png & done; wait`
3. **Read every image yourself** before Phil sees it. Check for:
   - misspelled words, and doubled or empty labels (e.g. "Diagnosis:" with nothing after it)
   - made-up people, signatures, case IDs, dates, times, `[Date]` template brackets
   - placeholder words printed literally ("(count)") — put example values in the prompt instead
   - wrong medicine: left/right labels flipped, wrong anatomy for the modality, a brain icon on a chest slide
4. **Fix it.**
   - Something to *delete* (a signature line, case IDs): `edit` mode works well. Keep the original
     in a `candidates/` folder first.
   - Something *structural* (layout, which label goes where): `edit` often returns the image
     unchanged. Fix the prompt and regenerate that slide.
   - When a fix belongs in every image, add it to the shared style line (e.g. "No patient or doctor
     names, signatures, case IDs, dates or times anywhere.") so the next run comes out clean.
   - A single stubborn word can be covered with a PowerPoint text box.
5. **Place on slides** with a "Mockup, synthetic data" caption. The worked example's deck script
   shows one image per slide on the Stanford template.

## Style that works for Phil

- **Minimal product-UI screenshots**: light theme, lots of white space, thin gray dividers, one navy
  accent, Inter font, crisp legible text, no gradients or glow, small "MOCKUP · SYNTHETIC DATA" label
  in a corner. A top bar naming the product, plus "Internal · de-identified" where it applies (never
  "PHI-compliant").
- **Fails**: "vision board" scenes with people, doctor icons, maps, glowing vaults. They read as AI-made.
- Tie each retrieval or product visual to a clinical question (e.g. "how were similar cases called?").
  Organize around search modes and clinical filters, not "recent" sorting, which means nothing to clinicians.
- Keep data-flow and architecture visuals for later slides; lead with what the clinician sees.
- Running record of Phil's slide preferences: the `phil-slide-style` memory.
