{{/*
Helpers. The address and reserved-name lists are joined by name rather than
inline so the template lines carry no comma or space that a YAML linter can
mistake for syntax.
*/}}
{{- define "cloud-dns.addresses" -}}
{{- join "," .Values.addresses -}}
{{- end -}}

{{- define "cloud-dns.reserved" -}}
{{- join " " .Values.reserved -}}
{{- end -}}

{{/*
Zone list views. `zones` is the source of truth: the names grow named.conf and the
dnsdist allow-list, the suffixes are quoted for Lua, the keys map zone to the
filename of its CSK inside the dnssec Secret, and the last three select the
Gateway-derived zone, the static ones, and those that serve native DNS-01 TXT
records (`nativeDns01: true`) for zonegen.py.
*/}}
{{- define "cloud-dns.zoneNames" -}}
{{- range $i, $z := .Values.zones }}{{ if $i }} {{ end }}{{ $z.name }}{{ end -}}
{{- end -}}

{{- define "cloud-dns.zoneSuffixes" -}}
{{- range $i, $z := .Values.zones }}{{ if $i }}, {{ end }}"{{ $z.name }}."{{ end -}}
{{- end -}}

{{- define "cloud-dns.zoneKeys" -}}
{{- range $i, $z := .Values.zones }}{{ if $i }} {{ end }}{{ $z.name }}={{ $z.keyFile }}{{ end -}}
{{- end -}}

{{- define "cloud-dns.tenantZone" -}}
{{- range .Values.zones }}{{ if eq .kind "tenants" }}{{ .name }}{{ end }}{{ end -}}
{{- end -}}

{{- define "cloud-dns.staticZones" -}}
{{- $static := list -}}
{{- range .Values.zones }}{{ if eq .kind "static" }}{{ $static = append $static .name }}{{ end }}{{ end -}}
{{- join "," $static -}}
{{- end -}}

{{- define "cloud-dns.challengeZones" -}}
{{- $zones := list -}}
{{- range .Values.zones }}{{ if .nativeDns01 }}{{ $zones = append $zones .name }}{{ end }}{{ end -}}
{{- join "," $zones -}}
{{- end -}}
