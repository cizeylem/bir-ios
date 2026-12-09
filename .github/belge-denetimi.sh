#!/bin/sh
# Belge denetimi: plan, başlatma, devir, prompt, rapor, araştırma ve as-built adlı md repoya girmez.
# Kural: AGENTS.md "Belge yalnız bugünü anlatır". Bilgi AGENTS.md ya da docs/ başvurusuna işlenir.
# Koşturma: sh .github/belge-denetimi.sh
# İzin listesi (yalnız fork'ta, upstream belgeleri için): sh .github/belge-denetimi.sh --izinli-yaz upstream/master
set -eu
cd "$(git rev-parse --show-toplevel)"

DESEN='(^|/)(PLAN|DEVIR|BRIF|BASLATMA|RAPOR|AS-?BUILT|ROADMAP|ARASTIRMA|ANALIZ|PROMPT|KOORDINASYON|SABAH-RAPORU|ELESTIRI|YOL-HARITASI)([-_.][^/]*)?\.md$|[-_](baslatma|devir|as-?built|prompt)\.md$|(^|/)(sohbet-notlari|plans|arastirma)/'
IZINLI=.github/belge-izinli.txt

if [ "${1:-}" = "--izinli-yaz" ]; then
  ref=${2:?"upstream ref'i ver, ör. upstream/master"}
  git ls-tree -r --name-only "$ref" | grep -iE "$DESEN" | LC_ALL=C sort > "$IZINLI" || true
  echo "$IZINLI: $(wc -l < "$IZINLI" | tr -d ' ') dosya ($ref)"
  exit 0
fi

bulunan=$(git ls-files -- '*.md' | grep -iE "$DESEN" || true)
if [ -n "$bulunan" ] && [ -f "$IZINLI" ]; then
  bulunan=$(printf '%s\n' "$bulunan" | grep -vxFf "$IZINLI" || true)
fi

if [ -n "$bulunan" ]; then
  echo "Bu belgeler repoya girmez (plan, başlatma, devir, prompt, rapor, araştırma, as-built):"
  printf '%s\n' "$bulunan" | sed 's/^/  /'
  echo "Bugün doğru kısmı AGENTS.md ya da docs/ başvurusuna işle, dosyayı sil."
  exit 1
fi
echo "Belge denetimi temiz."
