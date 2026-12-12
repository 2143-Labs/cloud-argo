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
