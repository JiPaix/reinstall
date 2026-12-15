package main

// The camera's second health check (camera.go): the video LensCast sends over
// RTSP, counted. On 2026-12-13 its H.264 encoder died: /snapshot kept
// answering and so did the RTSP server — DESCRIBE, SETUP and PLAY all fine —
// but not one byte of video followed, for two days.
//
// What LensCast's RTSP server does (read in its source, v0.2.6): RTP only
// inside the RTSP connection ("$" frames, TCP interleaved), its login asked on
// everything but OPTIONS (Digest, or Basic in its compatibility mode), a CSeq
// that must grow, four clients at most (a fifth is closed at once), and a
// keyframe forced at each PLAY, so a healthy stream's first bytes follow
// within a second. Its RTCP reports ride with the video: only the RTP channel
// is counted, in packets — at 15 frames a second even a black picture makes
// rtspEnough of them in under a second, where bytes would depend on the light.

import (
	"bufio"
	"crypto/md5"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/textproto"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	lenscastRTSP = "127.0.0.1:8554" // RTSP_PORT in android.sh
	rtspStream   = "/stream"

	rtspListen = 6 * time.Second // how long video may take to come after PLAY
	rtspEnough = 5               // RTP packets that make a stream: more than a server's lone parameter sets
)

// DESCRIBE, SETUP and PLAY together get this long (tests shorten it).
var rtspHandshake = 10 * time.Second

// rtspMedia plays the stream and returns the RTP packets of video received,
// up to rtspEnough: fewer after `listen` is no stream. A refused connection is
// an answer too (no RTSP server), and so is a server that takes the connection
// and never answers: 0. An error means the question couldn't be asked — the
// login refused, four clients already there — and says nothing of the stream.
func rtspMedia(addr, user, password string, listen time.Duration) (int, error) {
	n, err := rtspPlay(addr, user, password, listen)
	var timeout net.Error
	if errors.Is(err, syscall.ECONNREFUSED) || (errors.As(err, &timeout) && timeout.Timeout()) {
		return 0, nil
	}
	return n, err
}

func rtspPlay(addr, user, password string, listen time.Duration) (int, error) {
	conn, err := net.DialTimeout("tcp", addr, 5*time.Second)
	if err != nil {
		return 0, err
	}
	defer conn.Close()
	c := &rtspClient{conn: conn, r: bufio.NewReader(conn), user: user, password: password}
	url := "rtsp://" + addr + rtspStream

	conn.SetDeadline(time.Now().Add(rtspHandshake))
	hdr, sdp, err := c.request("DESCRIBE", url, "Accept: application/sdp")
	if err != nil {
		return 0, err
	}
	base := url
	if b := hdr.Get("Content-Base"); b != "" {
		base = b
	}
	hdr, _, err = c.request("SETUP", videoControl(string(sdp), base), "Transport: RTP/AVP/TCP;unicast;interleaved=0-1")
	if err != nil {
		return 0, err
	}
	session, _, _ := strings.Cut(hdr.Get("Session"), ";")
	session = strings.TrimSpace(session)
	c.channel = rtpChannel(hdr.Get("Transport"))
	if _, _, err = c.request("PLAY", url, "Session: "+session, "Range: npt=0.000-"); err != nil {
		return 0, err
	}

	// The video, until there is enough of it or the time is up.
	conn.SetDeadline(time.Now().Add(listen))
	for c.media < rtspEnough {
		err := c.frame()
		var timeout net.Error
		if errors.As(err, &timeout) && timeout.Timeout() {
			break // open and silent: that is "no video"
		}
		if err != nil {
			// Closed or garbled after PLAY: not a stream seen silent.
			return c.media, fmt.Errorf("after PLAY: %w", err)
		}
	}
	// Leaving frees one of the four places; the answer isn't waited for.
	conn.SetDeadline(time.Now().Add(2 * time.Second))
	c.send("TEARDOWN", url, "Session: "+session)
	return c.media, nil
}

type rtspClient struct {
	conn           net.Conn
	r              *bufio.Reader
	user, password string
	cseq           int
	auth           func(method, uri string) string // nil until a 401 asked for the login
	channel        byte                            // the interleaved channel carrying the video's RTP
	media          int                             // packets of it received so far
}

func (c *rtspClient) send(method, uri string, headers ...string) error {
	c.cseq++
	var b strings.Builder
	fmt.Fprintf(&b, "%s %s RTSP/1.0\r\nCSeq: %d\r\nUser-Agent: tablet-server\r\n", method, uri, c.cseq)
	if c.auth != nil {
		fmt.Fprintf(&b, "Authorization: %s\r\n", c.auth(method, uri))
	}
	for _, h := range headers {
		b.WriteString(h + "\r\n")
	}
	b.WriteString("\r\n")
	_, err := io.WriteString(c.conn, b.String())
	return err
}

// request sends one request and returns its 200 answer, logging in when a 401
// asks for it.
func (c *rtspClient) request(method, uri string, headers ...string) (textproto.MIMEHeader, []byte, error) {
	for try := 0; ; try++ {
		if err := c.send(method, uri, headers...); err != nil {
			return nil, nil, err
		}
		status, hdr, body, err := c.response()
		if err != nil {
			return nil, nil, fmt.Errorf("%s: %w", method, err)
		}
		if status == 401 && try == 0 && c.user != "" {
			if c.auth = authorizer(hdr.Values("Www-Authenticate"), c.user, c.password); c.auth != nil {
				continue
			}
		}
		if status != 200 {
			return nil, nil, fmt.Errorf("%s: RTSP %d", method, status)
		}
		return hdr, body, nil
	}
}

// response reads up to the next RTSP answer; video frames may come before it.
func (c *rtspClient) response() (int, textproto.MIMEHeader, []byte, error) {
	for {
		b, err := c.r.Peek(1)
		if err != nil {
			return 0, nil, nil, err
		}
		if b[0] != '$' {
			break
		}
		if err := c.frame(); err != nil {
			return 0, nil, nil, err
		}
	}
	tp := textproto.NewReader(c.r)
	line, err := tp.ReadLine()
	if err != nil {
		return 0, nil, nil, err
	}
	parts := strings.Fields(line)
	if len(parts) < 2 || !strings.HasPrefix(parts[0], "RTSP/") {
		return 0, nil, nil, fmt.Errorf("not an RTSP answer: %.40q", line)
	}
	status, err := strconv.Atoi(parts[1])
	if err != nil {
		return 0, nil, nil, fmt.Errorf("not an RTSP answer: %.40q", line)
	}
	hdr, err := tp.ReadMIMEHeader()
	if err != nil {
		return 0, nil, nil, err
	}
	var body []byte
	if n, _ := strconv.Atoi(hdr.Get("Content-Length")); n > 0 && n <= 1<<20 {
		body = make([]byte, n)
		if _, err := io.ReadFull(c.r, body); err != nil {
			return 0, nil, nil, err
		}
	}
	return status, hdr, body, nil
}

// frame reads one interleaved frame ("$", channel, 16-bit length, payload)
// and counts it when it is the video's RTP.
func (c *rtspClient) frame() error {
	var head [4]byte
	if _, err := io.ReadFull(c.r, head[:]); err != nil {
		return err
	}
	if head[0] != '$' {
		return errors.New("not an interleaved frame")
	}
	n := int(binary.BigEndian.Uint16(head[2:]))
	if _, err := c.r.Discard(n); err != nil {
		return err
	}
	if head[1] == c.channel {
		c.media++
	}
	return nil
}

// videoControl is the URL SETUP takes for the video track: its a=control in
// the SDP, added to base when relative.
func videoControl(sdp, base string) string {
	video := false
	for _, line := range strings.Split(sdp, "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "m=") {
			video = strings.HasPrefix(line, "m=video")
			continue
		}
		control, ok := strings.CutPrefix(line, "a=control:")
		if !video || !ok {
			continue
		}
		switch {
		case strings.Contains(control, "://"):
			return control
		case control == "*" || control == "":
			return base
		}
		return strings.TrimSuffix(base, "/") + "/" + control
	}
	return base
}

// rtpChannel reads the RTP channel out of SETUP's answer ("interleaved=0-1").
func rtpChannel(transport string) byte {
	for _, part := range strings.Split(transport, ";") {
		if v, ok := strings.CutPrefix(strings.TrimSpace(part), "interleaved="); ok {
			first, _, _ := strings.Cut(v, "-")
			if n, err := strconv.Atoi(first); err == nil && n >= 0 && n <= 255 {
				return byte(n)
			}
		}
	}
	return 0
}

// authorizer answers a 401's challenges: Digest (MD5) when offered, else
// Basic; nil when neither is. It returns what makes each request's
// Authorization header.
func authorizer(challenges []string, user, password string) func(method, uri string) string {
	basic := false
	for _, challenge := range challenges {
		scheme, rest, _ := strings.Cut(strings.TrimSpace(challenge), " ")
		switch strings.ToLower(scheme) {
		case "digest":
			p := authParams(rest)
			if alg := strings.ToUpper(p["algorithm"]); (alg == "" || alg == "MD5") && p["nonce"] != "" {
				return digest(p, user, password)
			}
		case "basic":
			basic = true
		}
	}
	if !basic {
		return nil
	}
	header := "Basic " + base64.StdEncoding.EncodeToString([]byte(user+":"+password))
	return func(string, string) string { return header }
}

func md5hex(s string) string {
	sum := md5.Sum([]byte(s))
	return hex.EncodeToString(sum[:])
}

// digest is RFC 2617's, with qop=auth when the server offers it (LensCast
// does, and wants the request count to grow).
func digest(p map[string]string, user, password string) func(method, uri string) string {
	ha1 := md5hex(user + ":" + p["realm"] + ":" + password)
	var qop bool
	for _, q := range strings.Split(p["qop"], ",") {
		qop = qop || strings.TrimSpace(q) == "auth"
	}
	random := make([]byte, 8)
	rand.Read(random)
	cnonce, count := hex.EncodeToString(random), 0
	return func(method, uri string) string {
		ha2 := md5hex(method + ":" + uri)
		h := fmt.Sprintf(`Digest username="%s", realm="%s", nonce="%s", uri="%s", algorithm=MD5`, user, p["realm"], p["nonce"], uri)
		if qop {
			count++
			nc := fmt.Sprintf("%08x", count)
			h += fmt.Sprintf(`, response="%s", qop=auth, nc=%s, cnonce="%s"`,
				md5hex(ha1+":"+p["nonce"]+":"+nc+":"+cnonce+":auth:"+ha2), nc, cnonce)
		} else {
			h += fmt.Sprintf(`, response="%s"`, md5hex(ha1+":"+p["nonce"]+":"+ha2))
		}
		if p["opaque"] != "" {
			h += fmt.Sprintf(`, opaque="%s"`, p["opaque"])
		}
		return h
	}
}

// authParams reads `key="value", key=value` pairs (lower-case keys).
func authParams(s string) map[string]string {
	p := map[string]string{}
	for s = strings.TrimLeft(s, " ,"); s != ""; s = strings.TrimLeft(s, " ,") {
		key, rest, ok := strings.Cut(s, "=")
		if !ok {
			break
		}
		var value string
		if strings.HasPrefix(rest, `"`) {
			value, s, _ = strings.Cut(rest[1:], `"`)
		} else {
			value, s, _ = strings.Cut(rest, ",")
		}
		p[strings.ToLower(strings.TrimSpace(key))] = strings.TrimSpace(value)
	}
	return p
}
