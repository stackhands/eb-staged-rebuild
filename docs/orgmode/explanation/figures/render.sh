#!/bin/bash
# Render each Graphviz drawing here to the SVG committed beside it, and a
# -dark.svg for the dark theme: the same drawing with light lines and text on
# a transparent background. The docs build never runs Graphviz; run this by
# hand after changing a .dot file:
#   pixi exec --spec graphviz bash docs/orgmode/explanation/figures/render.sh
set -euo pipefail
cd "$(dirname -- "$0")"
for dot in *.dot; do
    dot -Tsvg "$dot" -o "${dot%.dot}.svg"
    sed \
        -e 's/bgcolor="white"/bgcolor="transparent"/' \
        -e 's/"#555555"/"#B2DFDB"/g' \
        -e 's/"#999999"/"#80CBC4"/g' \
        -e 's/"#f4f4f4"/"#12332F"/g' \
        -e 's/"#ffffff"/"#0B2420"/g' \
        "$dot" |
        dot -Tsvg -Nfontcolor="#E0F2F1" -Efontcolor="#E0F2F1" -o "${dot%.dot}-dark.svg"
done
