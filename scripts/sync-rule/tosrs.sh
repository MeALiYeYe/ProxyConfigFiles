#!/usr/bin/env bash
set -e

# 保证从仓库根目录执行
cd "$(dirname "$0")/../.."

# 定义 sing-box 核心与输出目录
STATIC_DIR="Sing-box/static"
SING_BOX_PATH="$STATIC_DIR/sing-box"
OUTPUT_DIR="Sing-box/rule"
VERSION_FILE="Mihomo/static/version.json"

mkdir -p "$STATIC_DIR" "$OUTPUT_DIR"

# 如果文件存在且可执行，直接使用
if [ -x "$SING_BOX_PATH" ]; then
  echo "sing-box already exists in $SING_BOX_PATH, skip download"
  "$SING_BOX_PATH" version || true
else
  echo "sing-box not found in static directory, fetching latest release..."

  # 清理历史残留
  rm -f sing-box.tar.gz sing-box

  # 动态获取最新版本号
  LATEST_SING_BOX_VER=$(curl -sL "https://api.github.com/repos/SagerNet/sing-box/releases/latest" | jq -r '.tag_name')

  if [ -z "$LATEST_SING_BOX_VER" ] || [ "$LATEST_SING_BOX_VER" = "null" ]; then
    echo "Error: Failed to fetch the latest sing-box version from GitHub API."
    exit 1
  fi

  # Release 资产名不带 v 前缀：sing-box-1.14.13-linux-amd64.tar.gz
  VER_NO_V="${LATEST_SING_BOX_VER#v}"
  URL="https://github.com/SagerNet/sing-box/releases/download/${LATEST_SING_BOX_VER}/sing-box-${VER_NO_V}-linux-amd64.tar.gz"
  echo "Downloading sing-box ${LATEST_SING_BOX_VER} from: $URL"

  curl -L --fail --retry 3 --connect-timeout 10 -o sing-box.tar.gz "$URL"

  # 校验 gzip（防止下载到 HTML 报错页面）
  if ! file sing-box.tar.gz | grep -q gzip; then
    echo "Download failed (not gzip)"
    head -n 20 sing-box.tar.gz
    exit 1
  fi

  tar -xzf sing-box.tar.gz
  rm -f sing-box.tar.gz
  mv -f sing-box "$SING_BOX_PATH"
  chmod +x "$SING_BOX_PATH"

  # 顺便同步更新一下本地的 version.json 记录（如果该文件存在）
  if [ -f "$VERSION_FILE" ]; then
    jq ".sing_box = \"$LATEST_SING_BOX_VER\"" "$VERSION_FILE" > version.tmp && mv version.tmp "$VERSION_FILE"
  fi

  echo "sing-box ready in static directory:"
  "$SING_BOX_PATH" version || true
fi

# 每次重建输出目录
rm -rf "$OUTPUT_DIR"
mkdir -p "$OUTPUT_DIR"

# 将 Mihomo 规则集（payload YAML）转换为 sing-box source 格式（version 3，兼容 1.11+）
convert_payload_to_source() {
  python3 - "$1" "$2" << 'PY'
import json
import sys

src, dst = sys.argv[1], sys.argv[2]
domains, suffixes, keywords, ip_cidrs = [], [], [], []

with open(src, encoding="utf-8") as f:
    for raw in f:
        line = raw.strip()
        if not line or line.startswith("#") or line in ("payload:", "---"):
            continue
        if not line.startswith("- "):
            continue
        item = line[2:].strip().strip("'\"")
        kind, _, value = item.partition(",")
        if not value:
            value, kind = kind, ("DOMAIN-SUFFIX" if kind.startswith("+.") else "DOMAIN")
        value = value.strip()
        if value.startswith("+."):
            # mihomo 的 +.example.com 对应 sing-box 的 ".example.com"（匹配主域及子域）
            suffixes.append(value[1:])
        elif kind.upper() == "DOMAIN-SUFFIX":
            suffixes.append("." + value.lstrip("."))
        elif kind.upper() == "DOMAIN":
            domains.append(value)
        elif kind.upper() == "DOMAIN-KEYWORD":
            keywords.append(value)
        elif kind.upper() in ("IP-CIDR", "IP-CIDR6", "IPCIDR"):
            ip_cidrs.append(value.split(",")[0])
        else:
            print(f"[WARN] unsupported rule ignored: {item}", file=sys.stderr)

rules = []
if domains:
    rules.append({"domain": sorted(set(domains))})
if suffixes:
    rules.append({"domain_suffix": sorted(set(suffixes))})
if keywords:
    rules.append({"domain_keyword": sorted(set(keywords))})
if ip_cidrs:
    rules.append({"ip_cidr": sorted(set(ip_cidrs))})

with open(dst, "w", encoding="utf-8") as f:
    json.dump({"version": 3, "rules": rules}, f, ensure_ascii=False, indent=2)
PY
}

find Mihomo/rule -type f -name '*.yaml' | sort | while read -r file; do

  rel_path="${file#Mihomo/rule/}"
  name="${rel_path%.yaml}"
  output="$OUTPUT_DIR/$name.srs"

  mkdir -p "$(dirname "$output")"

  tmp_json=$(mktemp /tmp/sing-box-source-XXXXXX.json)

  convert_payload_to_source "$file" "$tmp_json"

  if ! "$SING_BOX_PATH" rule-set compile --output "$output" "$tmp_json"; then
    echo "Error: failed to compile $name" >&2
    rm -f "$tmp_json"
    exit 1
  fi

  echo "[SRS] $name → $output ($(wc -c < "$output") bytes)"

  rm -f "$tmp_json"

done
