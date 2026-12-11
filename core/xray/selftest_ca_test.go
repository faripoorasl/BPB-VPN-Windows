package xray

// The self-test's TLS trust: the MITM path re-signs the self-test's certificate
// with the app's own Domain-Fronting CA, and the client must accept it. On
// Android a user-installed CA is invisible to Go's verifier (it reads only the
// system's cacerts), so tlsRoots carries the CA explicitly; this is the
// hermetic proof of that mechanism (a real end-to-end run lives in the app's
// bpbcore service test).

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// writeCA lays down a CA (bpb-cert.crt) in dir like saveMitmCa does and returns
// the CA certificate and signer for issuing leaves.
func writeCA(t *testing.T, dir string) (*x509.Certificate, *ecdsa.PrivateKey) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("CA key: %v", err)
	}
	template := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "BPB Domain Fronting CA"},
		NotBefore:             time.Now().Add(-time.Minute),
		NotAfter:              time.Now().Add(time.Hour),
		IsCA:                  true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature,
		BasicConstraintsValid: true,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatalf("CA certificate: %v", err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatalf("parse CA: %v", err)
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	if err := os.WriteFile(filepath.Join(dir, "bpb-cert.crt"), certPEM, 0o644); err != nil {
		t.Fatalf("write CA: %v", err)
	}
	return cert, key
}

// leafCertificate issues a server certificate for host from the CA, like the
// MITM's "usage": "issue" decrypting inbound does for the probed site.
func leafCertificate(
	t *testing.T,
	ca *x509.Certificate,
	signer *ecdsa.PrivateKey,
	host string,
) tls.Certificate {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("leaf key: %v", err)
	}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: host},
		DNSNames:     []string{host},
		NotBefore:    time.Now().Add(-time.Minute),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, template, ca, &key.PublicKey, signer)
	if err != nil {
		t.Fatalf("leaf certificate: %v", err)
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatalf("parse leaf: %v", err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key, Leaf: leaf}
}

func TestSelfTestTrustsItsOwnCA(t *testing.T) {
	dir := t.TempDir()
	t.Setenv(envCert, dir)

	// No CA: the pool stays nil, the default verification is untouched.
	if pool := tlsRoots(); pool != nil {
		t.Fatal("without a CA file the roots must stay the system's own")
	}

	ca, signer := writeCA(t, dir)
	leaf := leafCertificate(t, ca, signer, "www.gstatic.com")

	listener, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{
		Certificates: []tls.Certificate{leaf},
		NextProtos:   []string{"http/1.1"},
	})
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	defer listener.Close()
	handshakes := make(chan error, 2)
	go func() {
		for range 2 {
			conn, err := listener.Accept()
			if err != nil {
				handshakes <- err
				return
			}
			handshakes <- conn.(*tls.Conn).HandshakeContext(t.Context())
			conn.Close()
		}
	}()

	// The self-test's client: tlsRoots must trust the CA-issued certificate.
	roots := tlsRoots()
	if roots == nil {
		t.Fatal("with a CA file the roots must include it")
	}
	conn, err := tls.Dial("tcp", listener.Addr().String(), &tls.Config{
		ServerName: "www.gstatic.com",
		RootCAs:    roots,
	})
	if err != nil {
		t.Fatalf("the self-test must trust its own CA: %v", err)
	}
	conn.Close()

	// And the default roots (what Android's Go sees) must reject it — the bug
	// this fixes: the CA is in the user store, Go reads only the system's.
	_, err = tls.Dial("tcp", listener.Addr().String(), &tls.Config{
		ServerName: "www.gstatic.com",
	})
	if err == nil {
		t.Fatal("the default roots must reject the CA-issued certificate")
	}
	if err := <-handshakes; err != nil {
		t.Fatalf("first server handshake: %v", err)
	}
	<-handshakes // the rejected one; the server side sees a client abort
}
