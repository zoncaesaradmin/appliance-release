// A deterministic OCI gzip stream using the same pinned Go compiler on every
// development/seed host. The input is the timestamp-normalized layer tar.
package main

import (
	"compress/gzip"
	"io"
	"os"
)

func main() {
	if len(os.Args) != 3 {
		panic("usage: compress-layer.go INPUT OUTPUT")
	}
	in, err := os.Open(os.Args[1])
	if err != nil {
		panic(err)
	}
	defer in.Close()
	out, err := os.OpenFile(os.Args[2], os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		panic(err)
	}
	writer := gzip.NewWriter(out)
	if _, err := io.Copy(writer, in); err != nil {
		panic(err)
	}
	if err := writer.Close(); err != nil {
		panic(err)
	}
	if err := out.Close(); err != nil {
		panic(err)
	}
}
