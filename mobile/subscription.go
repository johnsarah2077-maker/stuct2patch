package keyholecore

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"net/url"
	"strconv"
	"strings"

	"gopkg.in/yaml.v3"
)

// ParseSubscription accepts
//   - a Clash/mihomo YAML document (contains a "proxies:" section)
//   - a base64 encoded list of v2rayN style URIs
//   - a plain (not encoded) list of URIs
//
// and returns a JSON array of Node objects:
//
//	[{"name":"HK 01","type":"vmess","outbound":{...}}]
func ParseSubscription(content string) (string, error) {
	text := strings.TrimSpace(content)
	if text == "" {
		return "", errors.New("empty subscription")
	}
	var nodes []Node
	if looksLikeClashYAML(text) {
		var err error
		nodes, err = parseClash(text)
		if err != nil {
			return "", err
		}
	} else {
		body := text
		if decoded := decodeBase64Loose(text); decoded != "" && strings.Contains(decoded, "://") {
			body = decoded
		}
		nodes = parseURIList(body)
	}
	// Subscription providers add info pseudo-nodes such as "剩余流量：95 GB",
	// "距离下次重置剩余：3 天", "套餐到期：2027-01-01". They parse as vless
	// entries but are not proxies: keep them for display (shown as banners in
	// the node list) and flag them so the config builder skips them.
	usable := 0
	for i := range nodes {
		if isInfoNode(nodes[i].Name) {
			nodes[i].Info = true
			nodes[i].Outbound = nil
		} else {
			usable++
		}
	}
	if usable == 0 {
		return "", errors.New("no supported nodes found")
	}
	nodes = ensureUniqueNames(nodes)
	data, err := json.Marshal(nodes)
	if err != nil {
		return "", err
	}
	return string(data), nil
}

func looksLikeClashYAML(text string) bool {
	for _, line := range strings.Split(text, "\n") {
		t := strings.TrimSpace(line)
		if strings.HasPrefix(t, "proxies:") || strings.HasPrefix(t, "proxy-groups:") {
			return true
		}
	}
	return false
}

// isInfoNode reports whether a subscription entry is a traffic/expiry banner
// rather than a real proxy.
func isInfoNode(name string) bool {
	if name == "" {
		return false
	}
	for _, kw := range []string{"剩余流量", "距离下次", "套餐到期", "到期时间", "过期时间", "过期", "重置", "官网", "最新网址", "流量告警"} {
		if strings.Contains(name, kw) {
			return true
		}
	}
	lower := strings.ToLower(name)
	for _, kw := range []string{"expire", "traffic", "website", "reset"} {
		if strings.Contains(lower, kw) {
			return true
		}
	}
	return false
}

func ensureUniqueNames(nodes []Node) []Node {
	seen := make(map[string]int, len(nodes))
	for i := range nodes {
		if nodes[i].Name == "" {
			nodes[i].Name = "node-" + strconv.Itoa(i+1)
		}
		name := nodes[i].Name
		if n, ok := seen[name]; ok {
			seen[name] = n + 1
			nodes[i].Name = name + " (" + strconv.Itoa(n+1) + ")"
		} else {
			seen[name] = 1
		}
	}
	return nodes
}

// ---------------------------------------------------------------- helpers

func mget(m map[string]any, keys ...string) any {
	for _, k := range keys {
		if v, ok := m[k]; ok && v != nil {
			return v
		}
	}
	return nil
}

func str(v any) string {
	switch t := v.(type) {
	case string:
		return t
	case int:
		return strconv.Itoa(t)
	case int64:
		return strconv.FormatInt(t, 10)
	case float64:
		return strconv.FormatFloat(t, 'f', -1, 64)
	case bool:
		if t {
			return "true"
		}
		return "false"
	}
	return ""
}

func mstr(m map[string]any, keys ...string) string {
	return strings.TrimSpace(str(mget(m, keys...)))
}

func mint(m map[string]any, keys ...string) int {
	i, _ := strconv.Atoi(mstr(m, keys...))
	return i
}

func mbool(m map[string]any, keys ...string) bool {
	v := mget(m, keys...)
	switch t := v.(type) {
	case bool:
		return t
	case string:
		s := strings.ToLower(strings.TrimSpace(t))
		return s == "true" || s == "1" || s == "yes"
	case float64:
		return t != 0
	case int:
		return t != 0
	}
	return false
}

func mmap(m map[string]any, keys ...string) map[string]any {
	if m == nil {
		return nil
	}
	if out, ok := mget(m, keys...).(map[string]any); ok {
		return out
	}
	return nil
}

func mslice(m map[string]any, keys ...string) []string {
	list, ok := mget(m, keys...).([]any)
	if !ok {
		return nil
	}
	out := make([]string, 0, len(list))
	for _, item := range list {
		if s := str(item); s != "" {
			out = append(out, s)
		}
	}
	return out
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}

func isTrue(s string) bool {
	s = strings.ToLower(strings.TrimSpace(s))
	return s == "1" || s == "true" || s == "yes"
}

func splitTrim(s, sep string) []string {
	parts := strings.Split(s, sep)
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return out
}

func decodeBase64Loose(s string) string {
	var b strings.Builder
	for _, r := range strings.TrimSpace(s) {
		if r == '\n' || r == '\r' || r == ' ' || r == '\t' {
			continue
		}
		b.WriteRune(r)
	}
	clean := b.String()
	encodings := []*base64.Encoding{
		base64.StdEncoding,
		base64.RawStdEncoding,
		base64.URLEncoding,
		base64.RawURLEncoding,
	}
	for _, enc := range encodings {
		if dec, err := enc.DecodeString(clean); err == nil {
			return string(dec)
		}
	}
	return ""
}

func splitHostPort(s string) (string, int) {
	s = strings.TrimSpace(strings.TrimSuffix(s, "/"))
	if host, portText, err := net.SplitHostPort(s); err == nil {
		port, _ := strconv.Atoi(portText)
		return host, port
	}
	if i := strings.LastIndex(s, ":"); i > 0 {
		port, _ := strconv.Atoi(s[i+1:])
		return s[:i], port
	}
	return s, 0
}

func mergeMaps(base map[string]any, extra map[string]any) map[string]any {
	for k, v := range extra {
		base[k] = v
	}
	return base
}

// ---------------------------------------------------------------- clash yaml

type clashDocument struct {
	Proxies []map[string]any `yaml:"proxies"`
}

func parseClash(text string) ([]Node, error) {
	var doc clashDocument
	if err := yaml.Unmarshal([]byte(text), &doc); err != nil {
		return nil, err
	}
	nodes := make([]Node, 0, len(doc.Proxies))
	for _, m := range doc.Proxies {
		if n, ok := clashProxyToNode(m); ok {
			nodes = append(nodes, n)
		}
	}
	return nodes, nil
}

func clashTLS(m map[string]any, enabled bool) map[string]any {
	reality := mmap(m, "reality-opts")
	if !enabled && !mbool(m, "tls") && reality == nil {
		return nil
	}
	tls := map[string]any{"enabled": true}
	if sni := mstr(m, "servername", "sni"); sni != "" {
		tls["server_name"] = sni
	}
	if mbool(m, "skip-cert-verify") {
		tls["insecure"] = true
	}
	if alpn := mslice(m, "alpn"); len(alpn) > 0 {
		tls["alpn"] = alpn
	}
	if fp := mstr(m, "client-fingerprint"); fp != "" {
		tls["utls"] = map[string]any{"enabled": true, "fingerprint": fp}
	}
	if reality != nil {
		if pbk := mstr(reality, "public-key"); pbk != "" {
			r := map[string]any{"enabled": true, "public_key": pbk}
			if sid := mstr(reality, "short-id"); sid != "" {
				r["short_id"] = sid
			}
			tls["reality"] = r
			if _, ok := tls["utls"]; !ok {
				tls["utls"] = map[string]any{"enabled": true, "fingerprint": "chrome"}
			}
		}
	}
	return tls
}

func clashTransport(m map[string]any) map[string]any {
	network := strings.ToLower(mstr(m, "network"))
	switch network {
	case "ws":
		ws := mmap(m, "ws-opts")
		path := firstNonEmpty(mstr(ws, "path"), mstr(m, "ws-path"), "/")
		headers := map[string]any{}
		if h := mmap(ws, "headers"); h != nil {
			for k, v := range h {
				if s := str(v); s != "" {
					headers[k] = s
				}
			}
		}
		if h := mmap(m, "ws-headers"); h != nil {
			for k, v := range h {
				if s := str(v); s != "" && headers[k] == nil {
					headers[k] = s
				}
			}
		}
		tr := map[string]any{"type": "ws", "path": path}
		if len(headers) > 0 {
			tr["headers"] = headers
		}
		return tr
	case "grpc":
		g := mmap(m, "grpc-opts")
		svc := firstNonEmpty(mstr(g, "grpc-service-name"), mstr(m, "service-name"))
		return map[string]any{"type": "grpc", "service_name": svc}
	case "h2", "http":
		h2 := mmap(m, "h2-opts")
		tr := map[string]any{"type": "http"}
		if p := mstr(h2, "path"); p != "" {
			tr["path"] = p
		}
		if hosts := mslice(h2, "host"); len(hosts) > 0 {
			tr["host"] = hosts
		}
		return tr
	}
	return nil
}

func clashProxyToNode(m map[string]any) (Node, bool) {
	name := mstr(m, "name")
	typ := strings.ToLower(mstr(m, "type"))
	server := mstr(m, "server")
	port := mint(m, "port")
	if server == "" || port <= 0 {
		return Node{}, false
	}
	switch typ {
	case "ss":
		out := map[string]any{
			"type":         "shadowsocks",
			"server":       server,
			"server_port":  port,
			"method":       mstr(m, "cipher"),
			"password":     mstr(m, "password"),
		}
		if plugin := strings.ToLower(mstr(m, "plugin")); plugin != "" {
			opts := mmap(m, "plugin-opts")
			switch plugin {
			case "obfs":
				opt := "obfs=" + firstNonEmpty(mstr(opts, "mode"), "http")
				if h := mstr(opts, "host"); h != "" {
					opt += ";obfs-host=" + h
				}
				out["plugin"] = "obfs-local"
				out["plugin_opts"] = opt
			case "v2ray-plugin":
				parts := []string{"mode=websocket"}
				if h := mstr(opts, "host"); h != "" {
					parts = append(parts, "host="+h)
				}
				if p := mstr(opts, "path"); p != "" {
					parts = append(parts, "path="+p)
				}
				if mbool(opts, "tls") {
					parts = append(parts, "tls")
				}
				out["plugin"] = "v2ray-plugin"
				out["plugin_opts"] = strings.Join(parts, ";")
			}
		}
		return Node{Name: name, Type: "shadowsocks", Outbound: out}, true

	case "vmess":
		out := map[string]any{
			"type":        "vmess",
			"server":      server,
			"server_port": port,
			"uuid":        mstr(m, "uuid"),
			"security":    firstNonEmpty(mstr(m, "cipher"), "auto"),
			"alter_id":    mint(m, "alterId"),
		}
		if tls := clashTLS(m, mbool(m, "tls")); tls != nil {
			out["tls"] = tls
		}
		if tr := clashTransport(m); tr != nil {
			out["transport"] = tr
		}
		return Node{Name: name, Type: "vmess", Outbound: out}, true

	case "vless":
		out := map[string]any{
			"type":        "vless",
			"server":      server,
			"server_port": port,
			"uuid":        mstr(m, "uuid"),
		}
		if flow := mstr(m, "flow"); flow != "" {
			out["flow"] = flow
		}
		if tls := clashTLS(m, mbool(m, "tls")); tls != nil {
			out["tls"] = tls
		}
		if tr := clashTransport(m); tr != nil {
			out["transport"] = tr
		}
		return Node{Name: name, Type: "vless", Outbound: out}, true

	case "trojan":
		out := map[string]any{
			"type":        "trojan",
			"server":      server,
			"server_port": port,
			"password":    mstr(m, "password"),
		}
		if tls := clashTLS(m, true); tls != nil {
			out["tls"] = tls
		}
		if tr := clashTransport(m); tr != nil {
			out["transport"] = tr
		}
		return Node{Name: name, Type: "trojan", Outbound: out}, true

	case "hysteria2", "hy2":
		out := map[string]any{
			"type":        "hysteria2",
			"server":      server,
			"server_port": port,
			"password":    mstr(m, "password", "auth"),
		}
		if up := mint(m, "up"); up > 0 {
			out["up_mbps"] = up
		}
		if down := mint(m, "down"); down > 0 {
			out["down_mbps"] = down
		}
		if obfs := mstr(m, "obfs"); obfs != "" {
			out["obfs"] = map[string]any{
				"type":     obfs,
				"password": mstr(m, "obfs-password"),
			}
		}
		if tls := clashTLS(m, true); tls != nil {
			out["tls"] = tls
		}
		return Node{Name: name, Type: "hysteria2", Outbound: out}, true

	case "hysteria":
		out := map[string]any{
			"type":        "hysteria",
			"server":      server,
			"server_port": port,
			"auth_str":    mstr(m, "auth-str", "auth_str", "auth"),
		}
		if up := mint(m, "up"); up > 0 {
			out["up_mbps"] = up
		}
		if down := mint(m, "down"); down > 0 {
			out["down_mbps"] = down
		}
		if proto := mstr(m, "protocol"); proto != "" {
			out["protocol"] = proto
		}
		if obfs := mstr(m, "obfs"); obfs != "" {
			out["obfs"] = obfs
		}
		if tls := clashTLS(m, true); tls != nil {
			out["tls"] = tls
		}
		return Node{Name: name, Type: "hysteria", Outbound: out}, true

	case "tuic":
		out := map[string]any{
			"type":        "tuic",
			"server":      server,
			"server_port": port,
			"uuid":        mstr(m, "uuid"),
			"password":    mstr(m, "password"),
		}
		if cc := mstr(m, "congestion-controller"); cc != "" {
			out["congestion_control"] = cc
		}
		if mode := mstr(m, "udp-relay-mode"); mode != "" {
			out["udp_relay_mode"] = mode
		}
		if tls := clashTLS(m, true); tls != nil {
			out["tls"] = tls
		}
		return Node{Name: name, Type: "tuic", Outbound: out}, true

	case "socks5", "http":
		out := map[string]any{
			"type":        typ,
			"server":      server,
			"server_port": port,
		}
		if u := mstr(m, "username"); u != "" {
			out["username"] = u
		}
		if p := mstr(m, "password"); p != "" {
			out["password"] = p
		}
		if typ == "socks5" {
			out["version"] = "5"
		}
		return Node{Name: name, Type: typ, Outbound: out}, true
	}
	return Node{}, false
}

// ---------------------------------------------------------------- uri list

func parseURIList(body string) []Node {
	var nodes []Node
	for _, line := range strings.Split(body, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		var n Node
		var ok bool
		lower := strings.ToLower(line)
		switch {
		case strings.HasPrefix(lower, "ss://"):
			n, ok = parseSSURI(line)
		case strings.HasPrefix(lower, "vmess://"):
			n, ok = parseVmessURI(line)
		case strings.HasPrefix(lower, "vless://"):
			n, ok = parseVlessURI(line)
		case strings.HasPrefix(lower, "trojan://"):
			n, ok = parseTrojanURI(line)
		case strings.HasPrefix(lower, "hysteria2://"), strings.HasPrefix(lower, "hy2://"):
			n, ok = parseHysteria2URI(line)
		case strings.HasPrefix(lower, "tuic://"):
			n, ok = parseTUICURI(line)
		}
		if ok && n.Outbound != nil {
			nodes = append(nodes, n)
		}
	}
	return nodes
}

func parseSSURI(raw string) (Node, bool) {
	body := strings.TrimPrefix(strings.TrimPrefix(raw, "ss://"), "SS://")
	name := ""
	if i := strings.Index(body, "#"); i >= 0 {
		if unescaped, err := url.QueryUnescape(body[i+1:]); err == nil {
			name = unescaped
		} else {
			name = body[i+1:]
		}
		body = body[:i]
	}
	query := ""
	if i := strings.Index(body, "?"); i >= 0 {
		query = body[i+1:]
		body = body[:i]
	}
	var method, password, hostport string
	if i := strings.LastIndex(body, "@"); i >= 0 {
		userinfo := body[:i]
		hostport = body[i+1:]
		if strings.Contains(userinfo, ":") {
			parts := strings.SplitN(userinfo, ":", 2)
			method, password = parts[0], parts[1]
		} else if dec := decodeBase64Loose(userinfo); strings.Contains(dec, ":") {
			parts := strings.SplitN(dec, ":", 2)
			method, password = parts[0], parts[1]
		}
	} else if dec := decodeBase64Loose(body); dec != "" {
		if i := strings.LastIndex(dec, "@"); i >= 0 {
			userinfo := dec[:i]
			hostport = dec[i+1:]
			if parts := strings.SplitN(userinfo, ":", 2); len(parts) == 2 {
				method, password = parts[0], parts[1]
			}
		}
	}
	host, port := splitHostPort(hostport)
	if method == "" || host == "" || port <= 0 {
		return Node{}, false
	}
	out := map[string]any{
		"type":        "shadowsocks",
		"server":      host,
		"server_port": port,
		"method":      method,
		"password":    password,
	}
	if query != "" {
		if q, err := url.ParseQuery(query); err == nil {
			if plugin := q.Get("plugin"); plugin != "" {
				if i := strings.Index(plugin, ";"); i > 0 {
					pname := plugin[:i]
					popts := plugin[i+1:]
					switch pname {
					case "obfs-local", "simple-obfs":
						out["plugin"] = "obfs-local"
						out["plugin_opts"] = popts
					case "v2ray-plugin":
						out["plugin"] = "v2ray-plugin"
						out["plugin_opts"] = popts
					}
				}
			}
		}
	}
	return Node{Name: name, Type: "shadowsocks", Outbound: out}, true
}

func parseVmessURI(raw string) (Node, bool) {
	body := strings.TrimPrefix(strings.TrimPrefix(raw, "vmess://"), "VMESS://")
	if i := strings.Index(body, "#"); i >= 0 {
		body = body[:i]
	}
	dec := decodeBase64Loose(body)
	if dec == "" {
		return Node{}, false
	}
	var v map[string]any
	if err := json.Unmarshal([]byte(dec), &v); err != nil {
		return Node{}, false
	}
	server := mstr(v, "add")
	port := mint(v, "port")
	uuid := mstr(v, "id")
	if server == "" || port <= 0 || uuid == "" {
		return Node{}, false
	}
	out := map[string]any{
		"type":        "vmess",
		"server":      server,
		"server_port": port,
		"uuid":        uuid,
		"security":    firstNonEmpty(mstr(v, "scy"), "auto"),
		"alter_id":    mint(v, "aid"),
	}
	tlsFlag := strings.ToLower(mstr(v, "tls"))
	if tlsFlag == "tls" || tlsFlag == "true" {
		tls := map[string]any{"enabled": true}
		if sni := mstr(v, "sni"); sni != "" {
			tls["server_name"] = sni
		}
		if alpn := mstr(v, "alpn"); alpn != "" {
			if parts := splitTrim(alpn, ","); len(parts) > 0 {
				tls["alpn"] = parts
			}
		}
		if fp := mstr(v, "fp"); fp != "" {
			tls["utls"] = map[string]any{"enabled": true, "fingerprint": fp}
		}
		out["tls"] = tls
	}
	switch strings.ToLower(mstr(v, "net")) {
	case "ws":
		tr := map[string]any{"type": "ws", "path": firstNonEmpty(mstr(v, "path"), "/")}
		if h := mstr(v, "host"); h != "" {
			tr["headers"] = map[string]any{"Host": h}
		}
		out["transport"] = tr
	case "grpc":
		out["transport"] = map[string]any{"type": "grpc", "service_name": mstr(v, "path")}
	case "h2", "http":
		tr := map[string]any{"type": "http", "path": firstNonEmpty(mstr(v, "path"), "/")}
		if h := mstr(v, "host"); h != "" {
			tr["host"] = splitTrim(h, ",")
		}
		out["transport"] = tr
	}
	return Node{Name: mstr(v, "ps"), Type: "vmess", Outbound: out}, true
}

func tlsFromQuery(q url.Values) map[string]any {
	security := strings.ToLower(q.Get("security"))
	if security != "tls" && security != "reality" && q.Get("tls") != "1" {
		return nil
	}
	tls := map[string]any{"enabled": true}
	if sni := firstNonEmpty(q.Get("sni"), q.Get("peer")); sni != "" {
		tls["server_name"] = sni
	}
	if isTrue(q.Get("allowInsecure")) || isTrue(q.Get("insecure")) || isTrue(q.Get("skip-cert-verify")) {
		tls["insecure"] = true
	}
	if alpn := q.Get("alpn"); alpn != "" {
		if parts := splitTrim(alpn, ","); len(parts) > 0 {
			tls["alpn"] = parts
		}
	}
	fp := q.Get("fp")
	if fp == "" && security == "reality" {
		fp = "chrome"
	}
	if fp != "" {
		tls["utls"] = map[string]any{"enabled": true, "fingerprint": fp}
	}
	if security == "reality" {
		if pbk := q.Get("pbk"); pbk != "" {
			r := map[string]any{"enabled": true, "public_key": pbk}
			if sid := q.Get("sid"); sid != "" {
				r["short_id"] = sid
			}
			tls["reality"] = r
		}
	}
	return tls
}

func transportFromQuery(q url.Values) map[string]any {
	switch strings.ToLower(q.Get("type")) {
	case "ws":
		tr := map[string]any{"type": "ws", "path": firstNonEmpty(q.Get("path"), "/")}
		if host := q.Get("host"); host != "" {
			tr["headers"] = map[string]any{"Host": host}
		}
		return tr
	case "grpc":
		return map[string]any{"type": "grpc", "service_name": q.Get("serviceName")}
	case "http", "h2":
		tr := map[string]any{"type": "http", "path": firstNonEmpty(q.Get("path"), "/")}
		if host := q.Get("host"); host != "" {
			tr["host"] = splitTrim(host, ",")
		}
		return tr
	}
	return nil
}

func parseVlessURI(raw string) (Node, bool) {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" || u.User == nil {
		return Node{}, false
	}
	host := u.Hostname()
	port, _ := strconv.Atoi(u.Port())
	uuid := u.User.Username()
	if host == "" || port <= 0 || uuid == "" {
		return Node{}, false
	}
	q := u.Query()
	out := map[string]any{
		"type":        "vless",
		"server":      host,
		"server_port": port,
		"uuid":        uuid,
	}
	if flow := q.Get("flow"); flow != "" {
		out["flow"] = flow
	}
	if tls := tlsFromQuery(q); tls != nil {
		out["tls"] = tls
	}
	if tr := transportFromQuery(q); tr != nil {
		out["transport"] = tr
	}
	return Node{Name: u.Fragment, Type: "vless", Outbound: out}, true
}

func parseTrojanURI(raw string) (Node, bool) {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" || u.User == nil {
		return Node{}, false
	}
	host := u.Hostname()
	port, _ := strconv.Atoi(u.Port())
	password := u.User.Username()
	if p, ok := u.User.Password(); ok && p != "" {
		password = p
	}
	if host == "" || port <= 0 || password == "" {
		return Node{}, false
	}
	q := u.Query()
	out := map[string]any{
		"type":        "trojan",
		"server":      host,
		"server_port": port,
		"password":    password,
	}
	if tls := tlsFromQuery(q); tls != nil {
		out["tls"] = tls
	} else {
		out["tls"] = map[string]any{"enabled": true}
		if sni := q.Get("sni"); sni != "" {
			out["tls"].(map[string]any)["server_name"] = sni
		}
	}
	if tr := transportFromQuery(q); tr != nil {
		out["transport"] = tr
	}
	return Node{Name: u.Fragment, Type: "trojan", Outbound: out}, true
}

func parseHysteria2URI(raw string) (Node, bool) {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" || u.User == nil {
		return Node{}, false
	}
	host := u.Hostname()
	port, _ := strconv.Atoi(u.Port())
	password := u.User.Username()
	if p, ok := u.User.Password(); ok && p != "" {
		password = p
	}
	if host == "" || port <= 0 || password == "" {
		return Node{}, false
	}
	q := u.Query()
	out := map[string]any{
		"type":        "hysteria2",
		"server":      host,
		"server_port": port,
		"password":    password,
	}
	tls := map[string]any{"enabled": true}
	if sni := firstNonEmpty(q.Get("sni"), q.Get("peer")); sni != "" {
		tls["server_name"] = sni
	}
	if isTrue(q.Get("insecure")) || isTrue(q.Get("allowInsecure")) || isTrue(q.Get("skip-cert-verify")) {
		tls["insecure"] = true
	}
	out["tls"] = tls
	if obfs := q.Get("obfs"); obfs != "" {
		out["obfs"] = map[string]any{"type": obfs, "password": q.Get("obfs-password")}
	}
	return Node{Name: u.Fragment, Type: "hysteria2", Outbound: out}, true
}

func parseTUICURI(raw string) (Node, bool) {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" || u.User == nil {
		return Node{}, false
	}
	host := u.Hostname()
	port, _ := strconv.Atoi(u.Port())
	uuid := u.User.Username()
	password, _ := u.User.Password()
	if host == "" || port <= 0 || uuid == "" {
		return Node{}, false
	}
	q := u.Query()
	out := map[string]any{
		"type":        "tuic",
		"server":      host,
		"server_port": port,
		"uuid":        uuid,
		"password":    password,
	}
	if cc := q.Get("congestion_control"); cc != "" {
		out["congestion_control"] = cc
	}
	tls := map[string]any{"enabled": true}
	if sni := q.Get("sni"); sni != "" {
		tls["server_name"] = sni
	}
	if isTrue(q.Get("allow_insecure")) || isTrue(q.Get("insecure")) {
		tls["insecure"] = true
	}
	if alpn := q.Get("alpn"); alpn != "" {
		if parts := splitTrim(alpn, ","); len(parts) > 0 {
			tls["alpn"] = parts
		}
	}
	out["tls"] = tls
	return Node{Name: u.Fragment, Type: "tuic", Outbound: out}, true
}
