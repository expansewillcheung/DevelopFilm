#!/bin/bash
# 核对代码里用到的 SF Symbols 是否存在: 名字写错编译不报错, 界面上只会少一个图标
cd "$(dirname "$0")/.."
grep -rhoE '(systemImage|systemName|systemSymbolName|symbol): *("[^"]+"|[^,)]*\? *"[^"]+" *: *"[^"]+")' app/Sources | grep -oE '"[a-z0-9.]+"' | tr -d '"' | sort -u > /tmp/df-symbols.txt
# 以返回值形式给出的图标名: 含点号且全小写
grep -rhoE '(case [^:]*: *(return )?)"[a-z]+(\.[a-z0-9]+)+"' app/Sources/DevelopFilm/{Library,Editor} app/Sources/DevelopFilm/Core/Catalog.swift | grep -oE '"[a-z0-9.]+"' | tr -d '"' >> /tmp/df-symbols.txt
cat > /tmp/df-symbols.swift <<'S'
import AppKit
let names = Set(try! String(contentsOfFile: "/tmp/df-symbols.txt", encoding: .utf8).split(separator: "\n").map(String.init))
let bad = names.filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }.sorted()
print("\(names.count) 个图标, 不存在: \(bad)")
exit(bad.isEmpty ? 0 : 1)
S
swift /tmp/df-symbols.swift
