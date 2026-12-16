"""Make or edit an image with Gemini's image model ("Nano Banana") on Vertex AI, using your gcloud login.

Three modes:
  python3 -I gen_image.py gen  <prompts.md> <N> <out.png>        slide N's section + the shared style line
  python3 -I gen_image.py text "<prompt>" <out.png>               a one-off prompt
  python3 -I gen_image.py edit <in.png> "<instruction>" <out.png> send an image back with a correction

Project: $VERTEX_PROJECT, else `gcloud config get-value project`. Auth: application-default credentials
(`gcloud auth application-default login`). Model: $IMAGE_MODEL, default gemini-3-pro-image (Nano Banana
Pro); $IMAGE_ASPECT, default 16:9. Location is always `global`. See commands/nano-banana.md.
"""
import base64, json, os, re, subprocess, sys, urllib.error, urllib.request

MODEL = os.environ.get("IMAGE_MODEL", "gemini-3-pro-image")
ASPECT = os.environ.get("IMAGE_ASPECT", "16:9")


def project():
    p = os.environ.get("VERTEX_PROJECT") or subprocess.run(
        ["gcloud", "config", "get-value", "project"], capture_output=True, text=True).stdout.strip()
    if not p:
        sys.exit("No project: set VERTEX_PROJECT or run gcloud config set project <id>")
    return p


def prompt_for(prompts_path, n):
    """Prompts file format: a line 'Shared style for every prompt (append it): *...*' and '## Slide N. ...' sections."""
    src = open(prompts_path).read()
    style = re.search(r"Shared style for every prompt \(append it\): \*(.+?)\*\n", src)
    body = re.search(r"## Slide %s\..*?\n\n(?:Suggested slide title:.*?\n\n)?(.+?)(?:\n\n---|\Z)" % n, src, re.S)
    if not body:
        sys.exit(f"No '## Slide {n}.' section in {prompts_path}")
    return body.group(1).strip() + ("\n\n" + style.group(1) if style else "")


def call(parts, out):
    tok = subprocess.check_output(["gcloud", "auth", "application-default", "print-access-token"], text=True).strip()
    url = (f"https://aiplatform.googleapis.com/v1/projects/{project()}/locations/global"
           f"/publishers/google/models/{MODEL}:generateContent")
    body = {"contents": [{"role": "user", "parts": parts}],
            "generationConfig": {"responseModalities": ["IMAGE"], "imageConfig": {"aspectRatio": ASPECT}}}
    req = urllib.request.Request(url, json.dumps(body).encode(),
                                 {"Authorization": "Bearer " + tok, "Content-Type": "application/json"})
    try:
        resp = json.load(urllib.request.urlopen(req, timeout=300))
    except urllib.error.HTTPError as e:
        sys.exit(f"HTTP {e.code}: {e.read()[:600].decode()}")
    for p in resp["candidates"][0].get("content", {}).get("parts", []):
        if "inlineData" in p:
            open(out, "wb").write(base64.b64decode(p["inlineData"]["data"]))
            print("saved", out)
            return
    sys.exit("No image returned: " + json.dumps(resp)[:600])


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "gen" and len(sys.argv) == 5:
        call([{"text": prompt_for(sys.argv[2], sys.argv[3])}], sys.argv[4])
    elif mode == "text" and len(sys.argv) == 4:
        call([{"text": sys.argv[2]}], sys.argv[3])
    elif mode == "edit" and len(sys.argv) == 5:
        mime = "image/jpeg" if sys.argv[2].lower().endswith((".jpg", ".jpeg")) else "image/png"
        img = base64.b64encode(open(sys.argv[2], "rb").read()).decode()
        call([{"inlineData": {"mimeType": mime, "data": img}}, {"text": sys.argv[3]}], sys.argv[4])
    else:
        sys.exit(__doc__)
