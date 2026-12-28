package keyholecore

import (
	"encoding/json"
	"errors"
	"fmt"
)

// Node is one selectable outbound. Outbound is the sing-box outbound JSON
// object (without "tag", which is filled in from Name when the config is
// built).
type Node struct {
	Name     string         `json:"name"`
	Type     string         `json:"type"`
	Info     bool           `json:"info,omitempty"`   // traffic/expiry banner, not a proxy
	Outbound map[string]any `json:"outbound"`
}

// BuildConfig turns the node list into a complete sing-box config JSON:
//
//	mixed inbound (SOCKS5+HTTP) on 127.0.0.1:socksPort
//	selector "proxy" holding every node, default = selected
//	direct outbound for private addresses
//	clash_api on 127.0.0.1:clashPort (node switch + delay tests)
func BuildConfig(nodesJSON string, selected string, socksPort int32, clashPort int32, clashSecret string) (string, error) {
	var nodes []Node
	if err := json.Unmarshal([]byte(nodesJSON), &nodes); err != nil {
		return "", err
	}
	if len(nodes) == 0 {
		return "", errors.New("no nodes")
	}
	if socksPort <= 0 {
		socksPort = 10808
	}
	if clashPort <= 0 {
		clashPort = 9090
	}

	names := make([]string, 0, len(nodes))
	outbounds := make([]any, 0, len(nodes)+2)
	for i := range nodes {
		n := &nodes[i]
		if n.Info || n.Outbound == nil {
			continue
		}
		if n.Name == "" {
			n.Name = fmt.Sprintf("node-%d", i+1)
		}
		n.Outbound["tag"] = n.Name
		if _, ok := n.Outbound["type"]; !ok && n.Type != "" {
			n.Outbound["type"] = n.Type
		}
		names = append(names, n.Name)
		outbounds = append(outbounds, n.Outbound)
	}
	if len(names) == 0 {
		return "", errors.New("no usable outbounds")
	}

	defaultName := selected
	found := false
	for _, name := range names {
		if name == defaultName {
			found = true
			break
		}
	}
	if !found {
		defaultName = names[0]
	}

	selector := map[string]any{
		"type":      "selector",
		"tag":       "proxy",
		"outbounds": names,
		"default":   defaultName,
	}
	allOutbounds := make([]any, 0, len(outbounds)+2)
	allOutbounds = append(allOutbounds, selector)
	allOutbounds = append(allOutbounds, outbounds...)
	allOutbounds = append(allOutbounds, map[string]any{"type": "direct", "tag": "direct"})

	logOptions := map[string]any{"level": "info", "timestamp": true}
	if p := coreLogPath(); p != "" {
		logOptions["output"] = p
	}
	config := map[string]any{
		"log": logOptions,
		// A DNS server + default_domain_resolver are needed so sing-box can
		// resolve outbound server domains (and url-test hostnames). Without
		// them sing-box 1.13 fails dialing any domain-named node immediately.
		"dns": map[string]any{
			"servers": []any{
				// "local" is not usable inside an iOS app sandbox: sing-box's
				// local transport falls back to Go's pure resolver, which
				// reads /etc/resolv.conf ([::1]:53) and gets connection
				// refused. Use a plain UDP resolver instead.
				map[string]any{"type": "udp", "server": "223.5.5.5", "tag": "dns-udp"},
			},
		},
		"inbounds": []any{
			map[string]any{
				"type":        "mixed",
				"tag":         "mixed-in",
				"listen":      "127.0.0.1",
				"listen_port": socksPort,
			},
		},
		"outbounds": allOutbounds,
		"route": map[string]any{
			"final":                   "proxy",
			"auto_detect_interface":   false,
			"default_domain_resolver": map[string]any{"server": "dns-udp"},
			"rules": []any{
				map[string]any{"ip_is_private": true, "outbound": "direct"},
			},
		},
		"experimental": map[string]any{
			"clash_api": map[string]any{
				"external_controller": fmt.Sprintf("127.0.0.1:%d", clashPort),
				"secret":              clashSecret,
				"default_mode":        "Rule",
			},
		},
	}

	data, err := json.Marshal(config)
	if err != nil {
		return "", err
	}
	return string(data), nil
}
