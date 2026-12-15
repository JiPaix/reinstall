package main

import (
	"bufio"
	"encoding/base64"
	"fmt"
	"net"
	"net/textproto"
	"strconv"
	"strings"
	"testing"
	"time"
)

// fakeRTSP is LensCast's RTSP server as its source describes it (v0.2.6):
// the login on everything but OPTIONS, a CSeq that must grow, interleaved
// transport only, and after PLAY the video — or, with a dead encoder, nothing.
type fakeRTSP struct {
	digest    bool // Digest challenge; else Basic
	video     int  // RTP packets of 500 bytes sent after PLAY
	report    bool // an RTCP report on channel 1 after PLAY
	closeFast bool // four clients already there: closed at once
	mute      bool // takes the connection, never answers
	drop      bool // closes right after answering PLAY
	teardowns chan string
}

const (
	rtspUser, rtspPass = "homeassistant", "pw"
	rtspRealm          = "LensCast"
	rtspNonce          = "bm9uY2U"
)

func (f *fakeRTSP) serve(t *testing.T) string {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	f.teardowns = make(chan string, 4)
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go f.client(conn)
		}
	}()
	return ln.Addr().String()
}

func (f *fakeRTSP) allowed(method, uri, auth string, lastNC *int) bool {
	if !f.digest {
		return auth == "Basic "+base64.StdEncoding.EncodeToString([]byte(rtspUser+":"+rtspPass))
	}
	rest, ok := strings.CutPrefix(auth, "Digest ")
	if !ok {
		return false
	}
	p := authParams(rest)
	nc, err := strconv.ParseInt(p["nc"], 16, 32)
	if err != nil || int(nc) <= *lastNC || p["cnonce"] == "" || p["qop"] != "auth" || p["uri"] != uri {
		return false
	}
	ha1 := md5hex(rtspUser + ":" + rtspRealm + ":" + rtspPass)
	want := md5hex(ha1 + ":" + rtspNonce + ":" + p["nc"] + ":" + p["cnonce"] + ":auth:" + md5hex(method+":"+uri))
	if p["username"] != rtspUser || p["realm"] != rtspRealm || p["nonce"] != rtspNonce || p["response"] != want {
		return false
	}
	*lastNC = int(nc)
	return true
}

func (f *fakeRTSP) client(conn net.Conn) {
	defer conn.Close()
	if f.closeFast {
		return
	}
	if f.mute {
		time.Sleep(3 * time.Second)
		return
	}
	r := textproto.NewReader(bufio.NewReader(conn))
	lastCSeq, lastNC, setup := 0, 0, false
	const session = "7_19b2c3"
	for {
		line, err := r.ReadLine()
		if err != nil {
			return
		}
		hdr, err := r.ReadMIMEHeader()
		if err != nil {
			return
		}
		parts := strings.Fields(line)
		if len(parts) != 3 {
			return
		}
		method, uri := parts[0], parts[1]
		cseq, _ := strconv.Atoi(hdr.Get("Cseq"))
		answer := func(status string, lines ...string) {
			fmt.Fprintf(conn, "RTSP/1.0 %s\r\nCSeq: %d\r\n%s\r\n", status, cseq, strings.Join(append(lines, ""), "\r\n"))
		}
		if cseq <= lastCSeq {
			answer("400 Bad Request")
			continue
		}
		lastCSeq = cseq
		if !f.allowed(method, uri, hdr.Get("Authorization"), &lastNC) {
			challenge := `Basic realm="` + rtspRealm + `"`
			if f.digest {
				challenge = `Digest realm="` + rtspRealm + `", nonce="` + rtspNonce + `", opaque="lenscast-rtsp", algorithm=MD5, qop="auth"`
			}
			answer("401 Unauthorized", "WWW-Authenticate: "+challenge)
			continue
		}
		base := "rtsp://" + conn.LocalAddr().String() + "/stream"
		switch method {
		case "DESCRIBE":
			sdp := "v=0\r\ns=LensCast\r\na=control:*\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 H264/90000\r\na=control:trackID=0\r\n"
			answer("200 OK", "Content-Base: "+base+"/", "Content-Type: application/sdp", "Content-Length: "+strconv.Itoa(len(sdp)))
			conn.Write([]byte(sdp))
		case "SETUP":
			if uri != base+"/trackID=0" || !strings.Contains(hdr.Get("Transport"), "interleaved") {
				answer("461 Unsupported Transport")
				continue
			}
			setup = true
			answer("200 OK", "Transport: RTP/AVP/TCP;unicast;interleaved=0-1", "Session: "+session+";timeout=60")
		case "PLAY":
			if !setup || hdr.Get("Session") != session || uri != base {
				answer("454 Session Not Found")
				continue
			}
			answer("200 OK", "Session: "+session, "Range: npt=0.000-")
			if f.drop {
				return
			}
			if f.report {
				conn.Write(append([]byte{'$', 1, 0, 28}, make([]byte, 28)...))
			}
			for range f.video {
				conn.Write(append([]byte{'$', 0, 500 >> 8, 500 & 0xff}, make([]byte, 500)...))
			}
		case "TEARDOWN":
			f.teardowns <- hdr.Get("Session")
			answer("200 OK")
			return
		}
	}
}

func TestRTSPMedia(t *testing.T) {
	const listen = 300 * time.Millisecond
	defer func(d time.Duration) { rtspHandshake = d }(rtspHandshake)
	rtspHandshake = time.Second
	for _, c := range []struct {
		name   string
		server fakeRTSP
		pass   string
		media  bool
		fails  bool
	}{
		{name: "digest, video", server: fakeRTSP{digest: true, video: 6, report: true}, pass: rtspPass, media: true},
		{name: "basic, video", server: fakeRTSP{video: 6}, pass: rtspPass, media: true},
		// 2026-12-13: everything answers, only RTCP — or nothing — follows.
		{name: "dead encoder", server: fakeRTSP{digest: true}, pass: rtspPass},
		{name: "dead encoder, a report", server: fakeRTSP{digest: true, report: true}, pass: rtspPass},
		{name: "dead encoder, parameter sets", server: fakeRTSP{digest: true, video: 2}, pass: rtspPass},
		{name: "never answers", server: fakeRTSP{mute: true}, pass: rtspPass},
		{name: "dropped after PLAY", server: fakeRTSP{drop: true}, pass: rtspPass, fails: true},
		{name: "wrong password", server: fakeRTSP{digest: true, video: 6}, pass: "other", fails: true},
		{name: "four clients already", server: fakeRTSP{closeFast: true}, pass: rtspPass, fails: true},
	} {
		addr := c.server.serve(t)
		n, err := rtspMedia(addr, rtspUser, c.pass, listen)
		if (err != nil) != c.fails || (n >= rtspEnough) != c.media {
			t.Errorf("%s: %d packets, %v", c.name, n, err)
		}
		if err != nil || c.server.mute {
			continue
		}
		select {
		case got := <-c.server.teardowns:
			if got != "7_19b2c3" {
				t.Errorf("%s: TEARDOWN for session %q", c.name, got)
			}
		case <-time.After(2 * time.Second):
			t.Errorf("%s: left without a TEARDOWN", c.name)
		}
	}

	// No RTSP server at all (2026-11-11): an answer, not an error.
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	addr := ln.Addr().String()
	ln.Close()
	if n, err := rtspMedia(addr, rtspUser, rtspPass, listen); n != 0 || err != nil {
		t.Errorf("refused: %d packets, %v", n, err)
	}
}

func TestVideoControl(t *testing.T) {
	const base = "rtsp://127.0.0.1:8554/stream"
	audioFirst := "m=audio 0 RTP/AVP 97\r\na=control:trackID=1\r\nm=video 0 RTP/AVP 96\r\na=control:trackID=0\r\n"
	for _, c := range []struct{ sdp, base, want string }{
		{audioFirst, base + "/", base + "/trackID=0"},
		{audioFirst, base, base + "/trackID=0"},
		{"m=video 0 RTP/AVP 96\r\na=control:rtsp://h/x/track1\r\n", base, "rtsp://h/x/track1"},
		{"a=control:*\r\nm=video 0 RTP/AVP 96\r\n", base, base},
	} {
		if got := videoControl(c.sdp, c.base); got != c.want {
			t.Errorf("videoControl(%q, %q) = %q, want %q", c.sdp, c.base, got, c.want)
		}
	}
	if got := rtpChannel("RTP/AVP/TCP;unicast;interleaved=2-3"); got != 2 {
		t.Errorf("rtpChannel = %d", got)
	}
}
