package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"time"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type params map[string]any

type caller struct {
	ctx     context.Context
	session *mcp.ClientSession
	server  string
}

func (c caller) call(name string, args params, out any) error {
	request := &mcp.CallToolParams{Name: name, Arguments: args}
	reply, err := c.session.CallTool(c.ctx, request)
	if err != nil {
		return err
	}
	if len(reply.Content) != 1 {
		return fmt.Errorf("%s returned unexpected content", name)
	}
	text, ok := reply.Content[0].(*mcp.TextContent)
	if !ok {
		return fmt.Errorf("%s returned non-text content", name)
	}
	if reply.IsError {
		return fmt.Errorf("%s: %s", name, text.Text)
	}
	return json.Unmarshal([]byte(text.Text), out)
}

func (c caller) find(
	tool string, args params, name string,
) (json.RawMessage, error) {
	for {
		var page struct {
			Items []struct {
				Name string
				Ref  json.RawMessage
			}
			NextCursor string `json:"next_cursor"`
		}
		if err := c.call(tool, args, &page); err != nil {
			return nil, err
		}
		for _, item := range page.Items {
			if name == "" || item.Name == name {
				return item.Ref, nil
			}
		}
		if page.NextCursor == "" {
			return nil, errors.New("no matching observation")
		}
		tool = "next_page"
		args = params{"server_id": c.server, "cursor": page.NextCursor}
	}
}

func run(args []string) (err error) {
	if len(args) != 4 {
		return errors.New("usage: tmux-reader RELEASE POLICY ID NAME")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	command := exec.Command(args[0], "eval", "LibTmuxMcp.CLI.main()")
	command.Env = append(os.Environ(), "LIBTMUX_MCP_CONFIG="+args[1])
	command.Stderr = os.Stderr
	client := mcp.NewClient(&mcp.Implementation{
		Name: "tmux-reader", Version: "1",
	}, nil)
	transport := &mcp.CommandTransport{Command: command}
	options := &mcp.ClientSessionOptions{ProtocolVersion: "2025-11-25"}
	session, err := client.Connect(ctx, transport, options)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, session.Close()) }()

	if _, err := session.ListTools(ctx, nil); err != nil {
		return err
	}

	c := caller{ctx: ctx, session: session, server: args[2]}
	var catalogue struct{ Servers []struct{ ID string } }
	if err := c.call("list_servers", params{}, &catalogue); err != nil {
		return err
	}
	for _, server := range catalogue.Servers {
		if server.ID == c.server {
			return c.capture(args[3])
		}
	}
	return fmt.Errorf("server %q is absent from list_servers", c.server)
}

func (c caller) capture(name string) error {
	server := params{"server_id": c.server}
	session, err := c.find("list_sessions", server, name)
	if err != nil {
		return err
	}
	pane, err := c.find("list_panes", params{
		"server_id": c.server, "session_ref": session,
	}, "")
	if err != nil {
		return err
	}
	var result struct{ Encoding, Screen string }
	err = c.call("capture_pane", params{
		"server_id": c.server, "pane_ref": pane,
	}, &result)
	if err != nil {
		return err
	}
	screen := []byte(result.Screen)
	switch result.Encoding {
	case "utf8":
	case "base64":
		screen, err = base64.StdEncoding.DecodeString(result.Screen)
		if err != nil {
			return err
		}
	default:
		return fmt.Errorf("unknown screen encoding %q", result.Encoding)
	}
	_, err = os.Stdout.Write(screen)
	return err
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		log.Fatal(err)
	}
}
