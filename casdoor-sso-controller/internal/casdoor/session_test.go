package casdoor

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
)

// TestSessionClient_LoginStoresCookie asserts Login persists the session cookie
// on the client's jar so the subsequent CreateAccessKey calls are authenticated,
// that state=Active is sent, and that the returned credential is the one Casdoor
// generated and stored — read back via get-key — since 4.x's add-key ignores
// any client-supplied pair.
func TestSessionClient_LoginStoresCookie(t *testing.T) {
	var sawCookieOnAddKey, sawCookieOnGetKey bool
	var addBody map[string]any
	var getKeyID string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/login":
			http.SetCookie(w, &http.Cookie{Name: "casdoor_session_id", Value: "abc"})
			_ = json.NewEncoder(w).Encode(apiResp{Status: "ok", Data: json.RawMessage(`"built-in/admin"`)})
		case "/api/add-key":
			sawCookieOnAddKey = r.Header.Get("Cookie") != ""
			_ = json.NewDecoder(r.Body).Decode(&addBody)
			_ = json.NewEncoder(w).Encode(apiResp{Status: "ok", Data: json.RawMessage(`"Affected"`)})
		case "/api/get-key":
			sawCookieOnGetKey = r.Header.Get("Cookie") != ""
			getKeyID = r.URL.Query().Get("id")
			_ = json.NewEncoder(w).Encode(apiResp{Status: "ok", Data: json.RawMessage(`{"name":"n","accessKey":"server-ak","accessSecret":"server-as"}`)})
		}
	}))
	t.Cleanup(srv.Close)

	c := NewSessionClient(srv.URL, 0)
	if err := c.Login(context.Background(), "123"); err != nil {
		t.Fatalf("login: %v", err)
	}
	ak, as, err := c.CreateAccessKey(context.Background(), "n")
	if err != nil {
		t.Fatalf("create: %v", err)
	}
	if !sawCookieOnAddKey || !sawCookieOnGetKey {
		t.Fatalf("sent without the login cookie: add-key=%v get-key=%v", sawCookieOnAddKey, sawCookieOnGetKey)
	}
	if getKeyID != "built-in/n" {
		t.Fatalf("get-key id=%q, want built-in/n", getKeyID)
	}
	if ak != "server-ak" || as != "server-as" {
		t.Fatalf("got %q/%q, want the credential Casdoor stored", ak, as)
	}
	if addBody["state"] != "Active" {
		t.Fatalf("state=%v, want Active (inactive keys fail auth)", addBody["state"])
	}
	if addBody["user"] != "admin" || addBody["type"] != "User" {
		t.Fatalf("key scope wrong: %v", addBody)
	}
	// On 3.106 a client-supplied pair wins over Casdoor's, so sending one would
	// silently bring back the key Casdoor never stored.
	if _, ok := addBody["accessKey"]; ok {
		t.Fatalf("add-key must not send accessKey: %v", addBody)
	}
	if _, ok := addBody["accessSecret"]; ok {
		t.Fatalf("add-key must not send accessSecret: %v", addBody)
	}
}

func TestSessionClient_LoginError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(apiResp{Status: "error", Msg: "bad password"})
	}))
	t.Cleanup(srv.Close)
	c := NewSessionClient(srv.URL, 0)
	if err := c.Login(context.Background(), "wrong"); err == nil {
		t.Fatal("expected login error for non-ok status")
	}
}

// TestSessionClient_CreateAccessKey_NonOkIsError guards the conflict path: a
// non-ok add-key (e.g. duplicate name) must surface as an error so Run can
// delete the stale key and retry.
func TestSessionClient_CreateAccessKey_NonOkIsError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(apiResp{Status: "error", Msg: "duplicate"})
	}))
	t.Cleanup(srv.Close)
	c := NewSessionClient(srv.URL, 0)
	if _, _, err := c.CreateAccessKey(context.Background(), "n"); err == nil {
		t.Fatal("expected error for non-ok add-key")
	}
}

// TestSessionClient_CreateAccessKey_NoCredentialReadBackIsError: a get-key that
// returns no usable accessKey/accessSecret (missing, empty, or masked) must
// fail the mint, never persist a credential the manager can't authenticate with.
func TestSessionClient_CreateAccessKey_NoCredentialReadBackIsError(t *testing.T) {
	for _, tc := range []struct {
		name string
		data string
	}{
		{"key missing", `null`},
		{"fields empty", `{"name":"n","accessKey":"","accessSecret":""}`},
		{"secret masked", `{"name":"n","accessKey":"k","accessSecret":"***"}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				data := json.RawMessage(`"Affected"`)
				if r.URL.Path == "/api/get-key" {
					data = json.RawMessage(tc.data)
				}
				_ = json.NewEncoder(w).Encode(apiResp{Status: "ok", Data: data})
			}))
			t.Cleanup(srv.Close)
			c := NewSessionClient(srv.URL, 0)
			if _, _, err := c.CreateAccessKey(context.Background(), "n"); err == nil {
				t.Fatalf("expected error when get-key returns %s", tc.name)
			}
		})
	}
}

func TestSessionClient_DeleteAccessKey_SendsMinimalBody(t *testing.T) {
	var gotBody map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewDecoder(r.Body).Decode(&gotBody)
		_ = json.NewEncoder(w).Encode(apiResp{Status: "ok"})
	}))
	t.Cleanup(srv.Close)
	c := NewSessionClient(srv.URL, 0)
	if err := c.DeleteAccessKey(context.Background(), "stale"); err != nil {
		t.Fatalf("delete: %v", err)
	}
	if gotBody["owner"] != "built-in" || gotBody["name"] != "stale" {
		t.Fatalf("minimal body wrong: %v", gotBody)
	}
}

func TestSessionClient_HTTPError(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusBadGateway)
		_, _ = w.Write([]byte("<html>502</html>"))
	}))
	t.Cleanup(srv.Close)
	c := NewSessionClient(srv.URL, 0)
	if err := c.Login(context.Background(), "x"); err == nil {
		t.Fatal("expected error on HTTP 502")
	}
}
