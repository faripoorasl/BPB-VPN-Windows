package com.bpb

import android.content.Context
import java.io.File
import java.net.InetSocketAddress
import java.net.Socket

/**
 * The DPI-bypass core: ciadpi (hufrea/byedpi v0.17.3, byedpi/ in the repo, shipped as
 * libbyedpi.so). It serves a SOCKS5 proxy on [PORT] for Xray's proxy outbound and desyncs
 * every connection itself — split, disorder and fake packets, the tricks TLS fragmentation
 * alone can't do (see ServerlessMode.dpi). Nothing is decrypted: the direct mode that apps
 * ride too (Instagram and the YouTube app, which pin certificates).
 *
 * The args come from the serverless settings ("DPI core args", one flag set per line is not
 * supported: a single string, exactly like the binary's CLI); empty means [DEFAULT_ARGS],
 * byedpi's own example combo — disorder the ClientHello, re-send it whole on timeout/reset
 * (--auto=torst), and split it across TLS records (--tlsrec) so the DPI sees no full SNI.
 */
object DpiExit {
    /** The SOCKS5 port Xray's proxy outbound dials; matches XrayConfigBuilder.dpiPort. */
    const val PORT = 10831
    const val DEFAULT_ARGS = "--disorder 1 --auto=torst --tlsrec 1+s"

    /**
     * Runs the core and blocks until its SOCKS5 answers (however long; Disconnect is the way
     * to give up, like the other exit processes). ciadpi logs nothing when it is up, so ready
     * is the port answering; if it exits first (bad args), [ExitProcess.start] throws with its
     * last error line.
     */
    fun start(context: Context, args: String) {
        val binary = File(context.applicationInfo.nativeLibraryDir, "libbyedpi.so")
        val workDir = File(context.filesDir, "dpi").apply { mkdirs() }
        val argv = mutableListOf(
            binary.absolutePath,
            "-i", "127.0.0.1",
            "-p", PORT.toString(),
        )
        argv.addAll(args.ifBlank { DEFAULT_ARGS }.trim().split(Regex("\\s+")))
        CoreLog.append(
            context,
            CoreLog.DPI,
            "starting, args ${argv.drop(3).joinToString(" ")}",
        )
        ExitProcess.start(context, CoreLog.DPI, argv, workDir, ::parse, copyOutput = true) {
            for (i in 1..150) {
                try {
                    Socket().use { it.connect(InetSocketAddress("127.0.0.1", PORT), 300) }
                    ExitProcess.ready()
                    return@start
                } catch (_: Exception) {
                    Thread.sleep(200)
                }
            }
            // Thirty seconds without a listening port on a live process: report up anyway and
            // let the connections fail visibly.
            ExitProcess.ready()
        }
    }

    /** ciadpi is quiet while connected; only its error lines (bad args, failures) matter. */
    private fun parse(line: String): ExitProcess.Line = when {
        line.contains("invalid", ignoreCase = true) ||
            line.contains("unknown", ignoreCase = true) ||
            line.contains("unrecognized", ignoreCase = true) ||
            line.contains("failed", ignoreCase = true) -> ExitProcess.Line.Error(line)
        else -> ExitProcess.Line.None
    }
}
