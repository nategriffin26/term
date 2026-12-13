// Ported from Hex ios/HEXMobileTests/CleanupV3Tests.swift (also KeyboardRuntimeFixesTests' newline case and
// DictationControllerTests' cleanup cases), with an opt-in real-model smoke from Hex's
// src/dictation/cleanup/v2/v3/real_model_tests.rs and the decode and renderer cases of desktop Hex's
// src/dictation/cleanup/v2/v3/tests.rs that the iOS tests lacked.
import CryptoKit
import XCTest
import zlib
@testable import HexPipeline

final class CleanupV3Tests: XCTestCase {
    // MARK: - Fixtures & Helpers

    private static func fixtureJSON(
        prefixTokens: Bool = false,
        deleteOpeners: Bool = true,
        minPunctEditProb: Double = 0.5
    ) -> String {
        let zeros15 = "[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]"
        let trans15 = "[" + Array(repeating: zeros15, count: 15).joined(separator: ",") + "]"
        let zeros131 = "[" + Array(repeating: "0", count: 131).joined(separator: ",") + "]"
        let weight9x131 = "[" + Array(repeating: zeros131, count: 9).joined(separator: ",") + "]"
        return """
        {
          "schema_version": 3,
          "max_seq_len": 512,
          "expected_folded_matmuls": 45,
          "prefix_tokens": \(prefixTokens ? "true" : "false"),
          "action_crf": {"start": \(zeros15), "end": \(zeros15), "trans": \(trans15)},
          "punct_pair": {"weight": \(weight9x131), "bias": [0,0,0,0,0,0,0,0,0]},
          "decode": {"delete_openers": \(deleteOpeners ? "true" : "false"), "min_punct_edit_prob": \(minPunctEditProb)},
          "schema": {
            "heads": {
              "action": ["KEEP","B_OPENER","I_OPENER","S_FILLER","B_FILLER","I_FILLER","E_FILLER","S_RESTART","B_RESTART","I_RESTART","E_RESTART","B_REPARANDUM","I_REPARANDUM","B_CUE","I_CUE"],
              "punct_edit": ["KEEP_RAW","STRIP_PUNCT","SET_COMMA","SET_PERIOD","SET_QUESTION","SET_EXCLAMATION","SET_COLON","SET_NEWLINE","SET_BULLET"],
              "case_edit": ["KEEP_RAW","CAP_FIRST","LOWER_FIRST","ALL_CAPS"],
              "span": ["O","B_NUMBER","I_NUMBER","B_EMAIL","I_EMAIL","B_URL","I_URL","B_CODE","I_CODE","B_UNIT","I_UNIT"]
            }
          }
        }
        """
    }

    private static func testConfig(prefixTokens: Bool = false) throws -> CleanupV3Config {
        try CleanupV3Config.parse(fixtureJSON(prefixTokens: prefixTokens))
    }

    private static func keepLogits(count: Int) -> [CleanupV3Logits] {
        (0..<count).map { _ in
            var row = CleanupV3Logits()
            row.action[0] = 20
            row.casing[0] = 20
            row.span[0] = 20
            return row
        }
    }

    private static func tinyTokenizerJSON(prefixSpace: Bool = false, includePrefixTokens: Bool = true) throws -> String {
        var vocab: [String: Int] = [:]
        for (id, scalar) in BpeTokenizer.byteChars.enumerated() {
            vocab[String(scalar)] = id
        }
        var addedTokens: [[String: Any]] = []
        var nextID = 256
        for token in ["he", "hel", "lo", "hello"] {
            vocab[token] = nextID
            nextID += 1
        }
        for special in ["[CLS]", "[SEP]", "[MASK]"] {
            vocab[special] = nextID
            addedTokens.append(["id": nextID, "content": special])
            nextID += 1
        }
        if includePrefixTokens {
            for prefix in CleanupV3Config.requiredPrefixTokens {
                vocab[prefix] = nextID
                addedTokens.append(["id": nextID, "content": prefix])
                nextID += 1
            }
        }
        let payload: [String: Any] = [
            "added_tokens": addedTokens,
            "normalizer": ["type": "NFC"],
            "pre_tokenizer": [
                "type": "ByteLevel",
                "add_prefix_space": prefixSpace,
                "use_regex": true,
            ],
            "model": [
                "type": "BPE",
                "vocab": vocab,
                "merges": [["h", "e"], "he l", ["l", "o"], ["hel", "lo"]],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return String(decoding: data, as: UTF8.self)
    }

    private static func tempDir(_ suffix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hex-cleanup-v3-\(suffix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. Lossless Atomizer (`CleanupV3Atoms`)

    func testAtomsSplitLosslesslyAcrossCJKUrlsEmailsFlagsAndDashes() {
        let cjk = CleanupV3Atoms("  你好，world—um  ")
        XCTAssertEqual(cjk.leading, "  ")
        XCTAssertEqual(cjk.items.map(\.core), ["你", "好", "，", "world", "um"])
        XCTAssertEqual(cjk.items.map(\.trailingSep), ["", "", "", "—", "  "])
        XCTAssertEqual(cjk.modelWords(), ["你", "好", "，", "world—", "um"])

        let opaque = CleanupV3Atoms("--no-verify https://x.test/a--b a@b--c.io word--next")
        XCTAssertEqual(
            opaque.items.map(\.core),
            ["--no-verify", "https://x.test/a--b", "a@b--c.io", "word", "next"]
        )
        XCTAssertEqual(opaque.items[3].trailingSep, "--")

        for sample in [
            "",
            "   \t  ",
            "  So—um—the “useState”\t",
            "中文 and English。",
            "--no-verify  https://x.test/a--b",
            "“hi,” she said.",
        ] {
            let atoms = CleanupV3Atoms(sample)
            let rebuilt = atoms.leading + atoms.items.map { $0.core + $0.trailingSep }.joined()
            XCTAssertEqual(rebuilt, sample)
        }
    }

    // MARK: - 2. Byte-Level BPE, Prefix Tokens & Central-Margin Window Stitching

    func testBpeTokenizerPrefixTokensAndOverlappingCentralStitching() throws {
        let bpe = try BpeTokenizer.fromJSON(Self.tinyTokenizerJSON())
        XCTAssertEqual(bpe.encodeWord("hello"), [259])
        XCTAssertEqual(bpe.encodeWord("helo"), [257, UInt32(UInt8(ascii: "o"))])
        XCTAssertEqual(
            bpe.encodeWord("hello's,"),
            [259, UInt32(UInt8(ascii: "'")), UInt32(UInt8(ascii: "s")), UInt32(UInt8(ascii: ","))]
        )
        XCTAssertEqual(bpe.encodeWord("e\u{301}"), [0xC3, 0xA9])
        XCTAssertEqual(bpe.encodeWord("hello[MASK]lo"), [259, 262, 258])

        XCTAssertThrowsError(try BpeTokenizer.fromJSON(Self.tinyTokenizerJSON(prefixSpace: true)))
        XCTAssertThrowsError(try BpeTokenizer.fromJSON("{}"))

        let config = try CleanupV3Config.parse(Self.fixtureJSON(prefixTokens: true))
        var smallMaxConfig = config
        smallMaxConfig.maxSeqLen = 36

        let words = Array(repeating: "hello", count: 64)
        var windowRuns = 0
        var seenFirstWindowPrefix: [Int32] = []
        let stitched = try CleanupV3Engine.scoreWords(
            words,
            tokenizer: bpe,
            config: smallMaxConfig,
            asr: .apple,
            casual: true
        ) { ids in
            if windowRuns == 0 {
                seenFirstWindowPrefix = Array(ids.prefix(3))
            }
            windowRuns += 1
            return CleanupV3Config.widths.enumerated().map { headIdx, width in
                var flat = [Float](repeating: 0, count: ids.count * width)
                if headIdx == 0 {
                    for pos in 0..<ids.count {
                        flat[pos * width] = Float(pos)
                    }
                }
                return flat
            }
        }

        let appleID = try bpe.prefixID("<asr:apple>")
        let casualID = try bpe.prefixID("<style:casual>")
        XCTAssertEqual(seenFirstWindowPrefix, [Int32(bpe.clsID), appleID, casualID])
        XCTAssertEqual(windowRuns, 3)
        XCTAssertEqual(stitched.count, 64)
        // With 2 prefix tokens + CLS + SEP inside maxSeqLen=36 (room=32), local index i maps to token pos i+3.
        XCTAssertEqual(stitched[23].action[0], 26)
        XCTAssertEqual(stitched[24].action[0], 11)
        XCTAssertEqual(stitched[40].action[0], 11)
    }

    // MARK: - 3. Schema-3 Config, Head Validation & Span-CRF Posterior Gating

    func testSchema3ConfigAndSpanCRFGating() throws {
        let config = try Self.testConfig()
        XCTAssertEqual(config.expectedFoldedMatmuls, 45)
        XCTAssertEqual(CleanupV3Asr(engine: .parakeetV2), .parakeet)
        XCTAssertEqual(CleanupV3Asr(engine: .appleSpeech), .apple)
        XCTAssertFalse(CleanupV3Asr.parakeet.punctuated)
        XCTAssertTrue(CleanupV3Asr.apple.punctuated)
        XCTAssertTrue(CleanupV3Asr.qwen3.punctuated)

        for (from, to) in [
            ("\"schema_version\": 3", "\"schema_version\": 4"),
            ("B_OPENER", "DELETE_OPENER"),
            ("\"max_seq_len\": 512", "\"max_seq_len\": 2"),
        ] {
            XCTAssertThrowsError(try CleanupV3Config.parse(Self.fixtureJSON().replacingOccurrences(of: from, with: to)))
        }
        XCTAssertThrowsError(try CleanupV3Logits.fromHeads([[Float](repeating: 0, count: 15)], count: 1))
        let validHeads = CleanupV3Config.widths.map { [Float](repeating: 0, count: 2 * $0) }
        XCTAssertEqual(try CleanupV3Logits.fromHeads(validHeads, count: 2).count, 2)
        var nanHeads = validHeads
        nanHeads[0][0] = .nan
        XCTAssertThrowsError(try CleanupV3Logits.fromHeads(nanHeads, count: 2))

        // Span-CRF gates whole contiguous non-KEEP spans by exact forward-backward posterior mass.
        let crf = CleanupV3CRF.actionCRF(CleanupV3CRF.zeros(size: 15), keepBias: 0)
        var e1 = [Float](repeating: -20, count: 15)
        var e2 = [Float](repeating: -20, count: 15)
        e1[0] = 0
        e1[4] = 0.2   // B_FILLER
        e2[0] = 0
        e2[6] = 0.2   // E_FILLER
        XCTAssertEqual(crf.viterbi([e1, e2]), [4, 6])
        XCTAssertEqual(crf.gated([e1, e2], floor: 0.70), [0, 0], "below joint posterior floor reverts whole span")
        XCTAssertEqual(crf.gated([e1, e2], floor: 0.55), [4, 6], "above joint posterior floor keeps whole span")
    }

    // MARK: - 4. Pure Safety Kernel & Surviving-Pair Delta Renderer

    func testAllKeepByteIdentitySafetyVetoesAndSurvivingPairReadout() throws {
        var config = try Self.testConfig()
        config.punctPair.bias[0] = 20

        for text in [
            "  So—um—the “useState”\t",
            "中文 and English。",
            "--no-verify  https://x.test/a--b",
            "“hi,” she said.",
        ] {
            let atoms = CleanupV3Atoms(text)
            let logits = Self.keepLogits(count: atoms.items.count)
            for asr in [CleanupV3Asr.qwen3, .apple] {
                let decoded = try CleanupV3Decoder.decode(
                    atoms: atoms,
                    logits: logits,
                    config: config,
                    asr: asr,
                    protectedTerms: CleanupV3ProtectedTerms()
                )
                XCTAssertEqual(decoded.rendered, text)
            }
        }

        // Surviving pair strips comma at deletion seam while locking camelCase identifier case/punct.
        do {
            let atoms = CleanupV3Atoms("We can, uh, ship")
            var logits = Self.keepLogits(count: 4)
            logits[2].action[0] = 0
            logits[2].action[3] = 20
            var c = try Self.testConfig()
            c.punctPair.bias[1] = 20
            let result = try CleanupV3Decoder.decode(
                atoms: atoms,
                logits: logits,
                config: c,
                asr: .qwen3,
                protectedTerms: CleanupV3ProtectedTerms()
            )
            XCTAssertEqual(result.rendered, "We can ship")
            XCTAssertEqual(result.states, [0, 0, 3, 0])

            let codeAtoms = CleanupV3Atoms("useState uh, works")
            var codeLogits = Self.keepLogits(count: 3)
            codeLogits[1].action[0] = 0
            codeLogits[1].action[3] = 20
            codeLogits[0].casing[0] = 0
            codeLogits[0].casing[3] = 20
            c.punctPair.bias[1] = 0
            c.punctPair.bias[3] = 20
            let codeResult = try CleanupV3Decoder.decode(
                atoms: codeAtoms,
                logits: codeLogits,
                config: c,
                asr: .qwen3,
                protectedTerms: CleanupV3ProtectedTerms()
            )
            XCTAssertEqual(codeResult.rendered, "useState works")
        }

        // Protected atom inside an unpaired restart restores the entire structural span.
        do {
            let atoms = CleanupV3Atoms("I useState now")
            var logits = Self.keepLogits(count: 3)
            logits[0].action = [Float](repeating: 0, count: 15)
            logits[0].action[8] = 20
            logits[1].action = [Float](repeating: 0, count: 15)
            logits[1].action[10] = 20
            let result = try CleanupV3Decoder.decode(
                atoms: atoms,
                logits: logits,
                config: try Self.testConfig(),
                asr: .qwen3,
                protectedTerms: CleanupV3ProtectedTerms()
            )
            XCTAssertEqual(result.rendered, "I useState now")
            XCTAssertEqual(result.states, [0, 0, 0])
            XCTAssertEqual(result.restored, 2)
        }

        // Tail terminal migration, Parakeet unpunctuated gap edits, and intact-only ITN spans.
        do {
            let atoms = CleanupV3Atoms("two hundred uh.")
            var logits = Self.keepLogits(count: 3)
            logits[0].span[0] = 0
            logits[0].span[1] = 20
            logits[1].span[0] = 0
            logits[1].span[2] = 20
            logits[2].action = [Float](repeating: 0, count: 15)
            logits[2].action[3] = 20
            var c = try Self.testConfig()
            c.punctPair.bias[3] = 20
            XCTAssertEqual(
                try CleanupV3Decoder.decode(
                    atoms: atoms,
                    logits: logits,
                    config: c,
                    asr: .qwen3,
                    protectedTerms: CleanupV3ProtectedTerms()
                ).rendered,
                "200."
            )

            // Deleting half of the BIO run cancels ITN formatting for the remainder.
            logits[1].action = [Float](repeating: 0, count: 15)
            logits[1].action[3] = 20
            c.punctPair.bias[3] = 0
            c.punctPair.bias[0] = 20
            XCTAssertEqual(
                try CleanupV3Decoder.decode(
                    atoms: atoms,
                    logits: logits,
                    config: c,
                    asr: .qwen3,
                    protectedTerms: CleanupV3ProtectedTerms()
                ).rendered,
                "two"
            )
        }
    }

    // MARK: - 5. ITN, 24-Hour Clocks, Split Ranges & Post Passes

    func testITN24HourClocksSplitRangesAndDeveloperPostPasses() {
        for (words, expected) in [
            (["twenty", "thirty", "hours"], "20:30"),
            (["seven", "thirty", "a.m."], "7:30 am"),
            (["seven", "thirty", "p.m."], "7:30 pm"),
        ] {
            XCTAssertEqual(CleanupV3ITN.number(words), expected, "\(words)")
        }
        // Desktop's rule (itn/time.rs): a bare spoken pair is a clock time only after a time
        // preposition. Hex iOS formatted these without one.
        for (words, expected) in [
            (["twenty", "three", "thirty"], "23:30"),
            (["23", "59"], "23:59"),
            (["zero", "30"], "0:30"),
            (["18", "05"], "18:05"),
            (["18", "00"], "18:00"),
        ] {
            XCTAssertNil(CleanupV3ITN.number(words), "\(words)")
            XCTAssertEqual(CleanupV3ITN.formatWithContext(.number, tokens: words, prev: "at"), expected, "at \(words)")
        }
        XCTAssertEqual(CleanupV3ITN.number(["twenty", "one"]), "21")
        XCTAssertNil(CleanupV3ITN.number(["twenty", "thirty", "pm"]))
        for yearWords in [["twenty", "twenty", "six"], ["nineteen", "forty", "five"], ["twenty", "twenty"]] {
            XCTAssertFalse(CleanupV3ITN.number(yearWords)?.contains(":") ?? false)
        }

        for (heard, want) in [
            ("Let's meet on Thursday at 2.30.", "Let's meet on Thursday at 2:30."),
            ("from 09 to\t08,  30", "from 09:00 to\t08:30"),
            ("from 10 to 12, 15 to 17, 30 local", "from 10:00 to 12:15 to 17, 30 local"),
            ("at 0000", "at 00:00"),
            ("before 1800?", "before 18:00?"),
            ("2030 your time", "20:30 your time"),
            ("between 0 through 23, 05 utc", "between 0:00 through 23:05 utc"),
        ] {
            XCTAssertEqual(CleanupV3Clock.formatText(heard), want, heard)
        }
        for kept in [
            "in 2026",
            "by 2030",
            "since 1800",
            "port 1800",
            "at 1800 ms",
            "trading at 2.30 today",
            "Upgrade to version 2.30 today",
            "from 18 to 20, 30 people",
        ] {
            XCTAssertEqual(CleanupV3Clock.formatText(kept), kept, kept)
        }

        let vocab = CleanupV3Post.CompoundVocabulary(terms: [
            "CloudSync", "stream-kit", "NaN", "gRPC", "GPT4", "iOS", "InAn", "OnA",
        ])
        XCTAssertEqual(
            vocab.join("Handle n a n in g rpc on i os with gpt 4 and Cloud sync on stream kit."),
            "Handle NaN in gRPC on iOS with GPT4 and CloudSync on stream-kit."
        )
        XCTAssertEqual(
            vocab.join("Wait in an hour and put it on a shelf."),
            "Wait in an hour and put it on a shelf."
        )

        XCTAssertEqual(
            CleanupV3Post.finish("Hi Elena Morales, edit `src/rune_hud dot wgsl` on v two dot one and email Elena.morals at example dot com."),
            "Hi Elena Morales, edit `src/rune_hud.wgsl` on v2.1 and email elena.morales@example.com."
        )
        for proseTrap in ["put a dot on it", "section two dot one of the doc", "Check billing.ts at github.com"] {
            XCTAssertEqual(CleanupV3Post.finish(proseTrap), proseTrap, proseTrap)
        }
    }

    // MARK: - 6. Safe Zip Unpacker & Resumable Pinned Model Store

    private struct PackedEntry {
        var name: Data
        var contents: Data
        var deflate: Bool = true
        var mode: UInt32 = CleanupV3Archive.regularFileMode | 0o644
        var declaredSize: UInt32?
        var crcOverride: UInt32?
        var flags: UInt16 = 0
    }

    private static func rawDeflate(_ data: Data) throws -> Data {
        var stream = z_stream()
        let initRes = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        XCTAssertEqual(initRes, Z_OK)
        defer { deflateEnd(&stream) }

        var out = Data()
        let chunkSize = 16 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        data.withUnsafeBytes { rawIn in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(rawIn.count)
            var status: Int32 = Z_OK
            while status != Z_STREAM_END {
                var produced = 0
                buffer.withUnsafeMutableBufferPointer { outPtr in
                    stream.next_out = outPtr.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = zlib.deflate(&stream, Z_FINISH)
                    produced = chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    out.append(contentsOf: buffer[0..<produced])
                }
            }
        }
        return out
    }

    private static func buildZip(_ entries: [PackedEntry]) throws -> Data {
        func appendLE16(_ v: UInt16, to d: inout Data) {
            d.append(UInt8(truncatingIfNeeded: v))
            d.append(UInt8(truncatingIfNeeded: v >> 8))
        }
        func appendLE32(_ v: UInt32, to d: inout Data) {
            d.append(UInt8(truncatingIfNeeded: v))
            d.append(UInt8(truncatingIfNeeded: v >> 8))
            d.append(UInt8(truncatingIfNeeded: v >> 16))
            d.append(UInt8(truncatingIfNeeded: v >> 24))
        }

        var out = Data()
        var directory = Data()
        for entry in entries {
            let packed = entry.deflate ? try rawDeflate(entry.contents) : entry.contents
            let crc = entry.crcOverride ?? CleanupV3Archive.computeCRC32(entry.contents)
            let size = entry.declaredSize ?? UInt32(entry.contents.count)
            let method = entry.deflate ? CleanupV3Archive.deflated : CleanupV3Archive.stored
            let offset = UInt32(out.count)

            var shared = Data()
            appendLE16(20, to: &shared)
            appendLE16(entry.flags, to: &shared)
            appendLE16(method, to: &shared)
            appendLE32(0, to: &shared)
            appendLE32(crc, to: &shared)
            appendLE32(UInt32(packed.count), to: &shared)
            appendLE32(size, to: &shared)
            appendLE16(UInt16(entry.name.count), to: &shared)
            appendLE16(0, to: &shared)

            appendLE32(CleanupV3Archive.localHeader, to: &out)
            out.append(shared)
            out.append(entry.name)
            out.append(packed)

            appendLE32(CleanupV3Archive.centralHeader, to: &directory)
            appendLE16((CleanupV3Archive.unixCreator << 8) | 20, to: &directory)
            directory.append(shared)
            appendLE16(0, to: &directory)
            appendLE16(0, to: &directory)
            appendLE16(0, to: &directory)
            appendLE32(entry.mode << 16, to: &directory)
            appendLE32(offset, to: &directory)
            directory.append(entry.name)
        }

        let cdStart = UInt32(out.count)
        out.append(directory)
        appendLE32(CleanupV3Archive.endOfCentral, to: &out)
        appendLE16(0, to: &out)
        appendLE16(0, to: &out)
        appendLE16(UInt16(entries.count), to: &out)
        appendLE16(UInt16(entries.count), to: &out)
        appendLE32(UInt32(directory.count), to: &out)
        appendLE32(cdStart, to: &out)
        appendLE16(0, to: &out)
        return out
    }

    func testSafeZipUnpackerAndModelStoreInstallation() async throws {
        let scratch = try Self.tempDir("archive")
        defer { try? FileManager.default.removeItem(at: scratch) }

        let limits = CleanupV3Archive.Limits(entries: 16, bytes: 1 << 20)
        for badName in [
            "../evil",
            "cleanup-v3/../../evil",
            "cleanup-v3/./evil",
            "cleanup-v3//evil",
            "/tmp/evil",
            "cleanup-v3\\..\\evil",
            "other/evil",
            "cleanup-v3/nul\0byte",
        ] {
            XCTAssertNil(CleanupV3Archive.pathUnder(badName, root: "cleanup-v3"), badName)
        }

        // Reject symlink, encrypted entry, zip bomb, and CRC mismatch.
        let symlinkZip = try Self.buildZip([
            PackedEntry(name: Data("cleanup-v3/link".utf8), contents: Data("/etc/passwd".utf8), deflate: false, mode: 0o120_777),
        ])
        let bombZip = try Self.buildZip([
            PackedEntry(name: Data("cleanup-v3/bomb".utf8), contents: Data(repeating: 0, count: 20_000), declaredSize: 10),
        ])
        let crcZip = try Self.buildZip([
            PackedEntry(name: Data("cleanup-v3/file".utf8), contents: Data("weights".utf8), crcOverride: 1),
        ])
        for (idx, badData) in [symlinkZip, bombZip, crcZip].enumerated() {
            let zipURL = scratch.appendingPathComponent("bad-\(idx).zip")
            let outURL = scratch.appendingPathComponent("out-\(idx)", isDirectory: true)
            try badData.write(to: zipURL)
            try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
            XCTAssertThrowsError(
                try CleanupV3Archive.unpack(archive: zipURL, destination: outURL, root: "cleanup-v3", limits: limits)
            )
        }

        // Resumable `.partial` install + `.pin` receipt + recursive weight-hash `.mlmodelc` invalidation.
        let tokJSON = try Self.tinyTokenizerJSON()
        let runJSON = Self.fixtureJSON(prefixTokens: true)
        let validZip = try Self.buildZip([
            PackedEntry(name: Data("cleanup-v3/".utf8), contents: Data(), deflate: false, mode: CleanupV3Archive.directoryMode | 0o755),
            PackedEntry(name: Data("cleanup-v3/tokenizer.json".utf8), contents: Data(tokJSON.utf8)),
            PackedEntry(name: Data("cleanup-v3/runtime.json".utf8), contents: Data(runJSON.utf8)),
            PackedEntry(name: Data("cleanup-v3/CleanupTaggerV3.mlpackage/".utf8), contents: Data(), deflate: false, mode: CleanupV3Archive.directoryMode | 0o755),
            PackedEntry(name: Data("cleanup-v3/CleanupTaggerV3.mlpackage/Manifest.json".utf8), contents: Data("{\"v\":1}".utf8), deflate: false),
            PackedEntry(name: Data("cleanup-v3/CleanupTaggerV3.mlpackage/weights.bin".utf8), contents: Data(repeating: 7, count: 4096)),
        ])
        let sha = SHA256.hash(data: validZip).map { String(format: "%02x", $0) }.joined()
        let artifact = CleanupV3ModelStore.Artifact(
            tag: "model-cleanup-tagger-3",
            asset: "HexCleanupTagger-3-macos.zip",
            bytes: Int64(validZip.count),
            sha256: sha,
            root: "cleanup-v3",
            name: "HexCleanupTagger-3-macos"
        )
        let modelsDir = scratch.appendingPathComponent("models", isDirectory: true)

        // 1. Offline failure leaves `.partial` on disk and `cleanup-v3` absent.
        struct OfflineError: Error {}
        do {
            _ = try await CleanupV3ModelStore.installFolder(
                artifact: artifact,
                modelsDir: modelsDir,
                isReady: { CleanupV3ModelStore.isInstalled(in: $0, requirePin: true, artifact: artifact) }
            ) { partial in
                try validZip.prefix(64).write(to: partial)
                throw OfflineError()
            }
            XCTFail("expected offline failure")
        } catch is OfflineError {}
        XCTAssertFalse(CleanupV3ModelStore.isInstalled(
            in: modelsDir.appendingPathComponent("cleanup-v3"),
            requirePin: true,
            artifact: artifact
        ))

        // 2. Resumed install sees the 64-byte `.partial`, completes, writes `.pin`, and removes `.partial`.
        let installed = try await CleanupV3ModelStore.installFolder(
            artifact: artifact,
            modelsDir: modelsDir,
            isReady: { CleanupV3ModelStore.isInstalled(in: $0, requirePin: true, artifact: artifact) }
        ) { partial in
            XCTAssertEqual(CleanupV3ModelStore.fileSize(of: partial), 64)
            try validZip.write(to: partial)
        }
        XCTAssertTrue(CleanupV3ModelStore.isInstalled(in: installed, requirePin: true, artifact: artifact))
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.partialURL(in: modelsDir).path))

        // 3. Updating `weights.bin` alone (with identical `Manifest.json`) invalidates cached `.mlmodelc`.
        var compiles = 0
        let compileStub: (URL, URL) throws -> Void = { _, staging in
            compiles += 1
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        }
        let firstCompiled = try CleanupV3ModelStore.resolveCompiledModelURL(in: installed, compile: compileStub)
        let cachedCompiled = try CleanupV3ModelStore.resolveCompiledModelURL(in: installed, compile: compileStub)
        XCTAssertEqual(firstCompiled, cachedCompiled)
        XCTAssertEqual(compiles, 1)

        try Data(repeating: 9, count: 4096).write(
            to: installed.appendingPathComponent("CleanupTaggerV3.mlpackage/weights.bin")
        )
        let secondCompiled = try CleanupV3ModelStore.resolveCompiledModelURL(in: installed, compile: compileStub)
        XCTAssertNotEqual(firstCompiled, secondCompiled)
        XCTAssertEqual(compiles, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstCompiled.path))
    }

    // MARK: - 7. Engine Budget, Gating & DictationController Integration

    func testEngineTimeoutBudgetAndConsistentCleanupTaggerSettingsGating() async throws {
        XCTAssertEqual(CleanupV3Budget.forText("um so we ship", loaded: false), .loading)
        XCTAssertEqual(CleanupV3Budget.forText("um so we ship", loaded: true), .warm(0.350))
        let twoWindows = Array(repeating: "word", count: 301).joined(separator: " ")
        XCTAssertEqual(CleanupV3Budget.forText(twoWindows, loaded: true), .warm(0.600))

        let slowEngine = CleanupV3Engine(
            scorer: { words, _, _ in
                Thread.sleep(forTimeInterval: 0.080)
                return (Self.keepLogits(count: words.count), try Self.testConfig())
            },
            budget: 0.005
        )
        let timedOut = await slowEngine.clean("Um, so we ship.")
        XCTAssertNil(timedOut, "expired cleanup budget fails open cleanly")

        // HexPipeline.run must NOT invoke cleanupOverride when Clean up what I say is off!
        let disabledStages = await HexPipeline(
            style: .polished,
            language: "en-US",
            numbersAsDigits: true,
            cleanupTagger: false
        ).run("Test one two three and five point five", cleanupOverride: { _ in
            XCTFail("cleanupOverride must never run when Clean up what I say is off")
            return "WRONG"
        })
        XCTAssertEqual(disabledStages.tagged, "Test 1, 2, 3 and 5.5")
    }

    // MARK: - CleanupV3 Newline & Paragraph Preservation

    func testCleanupTaggerPreservesNewlinesAndParagraphBreaks() async throws {
        let configJSON = """
        {
          "schema_version": 3,
          "max_seq_len": 512,
          "expected_folded_matmuls": 45,
          "prefix_tokens": true,
          "action_crf": {
            "start": [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
            "end": [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
            "trans": [
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]
            ]
          },
          "punct_pair": {
            "weight": [
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,40,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0],
              [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]
            ],
            "bias": [20,0,0,0,0,0,0,0,0]
          },
          "schema": {
            "heads": {
              "action": ["KEEP","B_OPENER","I_OPENER","S_FILLER","B_FILLER","I_FILLER","E_FILLER","S_RESTART","B_RESTART","I_RESTART","E_RESTART","B_REPARANDUM","I_REPARANDUM","B_CUE","I_CUE"],
              "punct_edit": ["KEEP_RAW","STRIP_PUNCT","SET_COMMA","SET_PERIOD","SET_QUESTION","SET_EXCLAMATION","SET_COLON","SET_NEWLINE","SET_BULLET"],
              "case_edit": ["KEEP_RAW","CAP_FIRST","LOWER_FIRST","ALL_CAPS"],
              "span": ["O","B_NUMBER","I_NUMBER","B_EMAIL","I_EMAIL","B_URL","I_URL","B_CODE","I_CODE","B_UNIT","I_UNIT"]
            }
          }
        }
        """
        let config = try CleanupV3Config.parse(configJSON)
        let engine = CleanupV3Engine(scorer: { words, _, _ in
            let logits = words.map { word -> CleanupV3Logits in
                var l = CleanupV3Logits()
                let norm = CleanupV3ITN.norm(word)
                l.action[norm == "um" || norm == "uh" ? 3 : 0] = 20
                l.casing[0] = 20
                l.span[0] = 20
                return l
            }
            return (logits, config)
        })

        let input = "First line, um, here.\n\n  \nSecond line, uh, there."
        let rawCleaned = await engine.clean(input)
        let cleaned = try XCTUnwrap(rawCleaned)
        XCTAssertTrue(cleaned.contains("\n\n  \n"), "paragraph and blank-line whitespace preserved: \(cleaned.debugDescription)")
        XCTAssertEqual(
            cleaned.components(separatedBy: "\n"),
            ["First line here.", "", "  ", "Second line there."]
        )
    }

    // MARK: - Renderer guards from desktop Hex (src/dictation/cleanup/v2/v3/tests.rs)

    private static func rendered(
        _ raw: String,
        config: CleanupV3Config,
        asr: CleanupV3Asr = .qwen3,
        logits: (inout [CleanupV3Logits]) -> Void
    ) throws -> String {
        let atoms = CleanupV3Atoms(raw)
        var rows = keepLogits(count: atoms.items.count)
        logits(&rows)
        return try CleanupV3Decoder.decode(
            atoms: atoms, logits: rows, config: config, asr: asr, protectedTerms: CleanupV3ProtectedTerms()
        ).rendered
    }

    /// Deletes the first `count` atoms as a filler (one) or a restart (two or more).
    private static func deletePrefix(_ rows: inout [CleanupV3Logits], count: Int) {
        let zeros = [Float](repeating: 0, count: 15)
        if count == 1 {
            rows[0].action = zeros
            rows[0].action[3] = 20
            return
        }
        rows[0].action = zeros
        rows[0].action[8] = 20
        for index in 1..<(count - 1) {
            rows[index].action = zeros
            rows[index].action[9] = 20
        }
        rows[count - 1].action = zeros
        rows[count - 1].action[10] = 20
    }

    func testPrefixDeletionPromotesSentenceStartWithoutBreakingLowercaseOrLockedSurfaces() throws {
        var config = try Self.testConfig()
        config.punctPair.bias[0] = 20
        for (raw, deleted, expected) in [
            ("Like look at the diff.", 1, "Look at the diff."),
            ("I mean, you should check that.", 2, "You should check that."),
            ("Like if I want to run it.", 1, "If I want to run it."),
            ("Let's wait, let's go ahead.", 2, "Let's go ahead."),
            ("like look at the diff.", 1, "look at the diff."),
            ("Like useState is better.", 1, "useState is better."),
            ("Like iPhone builds pass.", 1, "iPhone builds pass."),
            ("Like macOS runners pass.", 1, "macOS runners pass."),
            ("Like src/main.rs failed.", 1, "src/main.rs failed."),
            ("Like https://example.com loaded.", 1, "https://example.com loaded."),
            ("Like foo_bar works.", 1, "foo_bar works."),
        ] {
            let output = try Self.rendered(raw, config: config) { Self.deletePrefix(&$0, count: deleted) }
            XCTAssertEqual(output, expected, raw)
        }
    }

    func testPrefixDeletionHandlesCapitalizedStuttersQuotesAndLowercaseCLICommands() throws {
        var config = try Self.testConfig()
        config.punctPair.bias[0] = 20
        for (raw, deleted, expected) in [
            ("Um, sort of walk through the steps.", 1, "Sort of walk through the steps."),
            ("Can you can you audit the module?", 2, "Can you audit the module?"),
            ("What, what should we build next?", 1, "What should we build next?"),
            ("uh, Can you can you check this?", 3, "Can you check this?"),
            ("“Um,” sort of walk through it.", 1, "Sort of walk through it."),
            ("Um, git status.", 1, "git status."),
            ("Um, cargo check", 1, "cargo check"),
            ("Like npm install", 1, "npm install"),
            ("Um, git --version", 1, "git --version"),
            ("Um, git history matters.", 1, "Git history matters."),
        ] {
            let output = try Self.rendered(raw, config: config) { Self.deletePrefix(&$0, count: deleted) }
            XCTAssertEqual(output, expected, raw)
        }

        // Deleting a capitalized opener at the start of sentence 2 also promotes the surviving verb.
        let second = try Self.rendered("Close the handle. Sorry, make that a helper.", config: config) { rows in
            rows[3].action = [Float](repeating: 0, count: 15)
            rows[3].action[3] = 20
        }
        XCTAssertEqual(second, "Close the handle. Make that a helper.")
    }

    /// Term's bench (Parakeet V2): "Okay, so in OMPA, open app slash sources …" came back
    /// "Okay, So In OMPA, …": CAP_FIRST only applies where a sentence starts.
    func testCapFirstIsSuppressedAfterCommasAndMidClauseButAllowedAfterTerminals() throws {
        var config = try Self.testConfig()
        config.punctPair.bias[0] = 20
        for (raw, capital, expected) in [
            ("Okay, should we deploy?", 1, "Okay, should we deploy?"),
            ("Sorry, be concise here.", 1, "Sorry, be concise here."),
            ("Wait, maybe check the logs.", 1, "Wait, maybe check the logs."),
            ("on our page we see metrics", 3, "on our page we see metrics"),
            ("on our page Alice sees metrics", 3, "on our page Alice sees metrics"),
            ("First sentence. next sentence.", 2, "First sentence. Next sentence."),
            ("Ready? let's ship.", 1, "Ready? Let's ship."),
            ("Note: check the output.", 1, "Note: Check the output."),
        ] {
            let output = try Self.rendered(raw, config: config) { rows in
                rows[capital].casing = [Float](repeating: 0, count: 4)
                rows[capital].casing[1] = 20
            }
            XCTAssertEqual(output, expected, raw)
        }

        // Even when Parakeet inserts a comma right before a CAP_FIRST prediction, CAP_FIRST is suppressed.
        var comma = try Self.testConfig()
        comma.punctPair.bias[0] = 20
        comma.punctPair.weight[2][0] = 40
        let output = try Self.rendered("once a day make sure", config: comma, asr: .parakeet) { rows in
            rows[3].casing = [Float](repeating: 0, count: 4)
            rows[3].casing[1] = 20
            rows[2].left[0] = 1
        }
        XCTAssertEqual(output, "once a day, make sure")
    }

    func testNonseamPeriodAndQuestionAreBlockedOnDanglingArticlesAndPrepositions() throws {
        for (raw, split, edit, expected) in [
            ("shouldn't we use the don't we have", 3, 4, "shouldn't we use the don't we have"),
            ("what are the i cannot tell", 2, 4, "what are the i cannot tell"),
            ("pick a do not skip", 1, 3, "pick a do not skip"),
            ("Option A next step", 1, 3, "Option A. next step"),
            ("are we ready for did you check", 3, 4, "are we ready for did you check"),
            ("what is this used for can we remove it", 4, 4, "what is this used for? can we remove it"),
        ] {
            var config = try Self.testConfig()
            config.punctPair.bias[0] = 20
            config.punctPair.weight[edit][0] = 40
            let output = try Self.rendered(raw, config: config, asr: .parakeet) { rows in
                rows[split].left[0] = 1
            }
            XCTAssertEqual(output, expected, raw)
        }
    }

    private static let zeros15 = [Float](repeating: 0, count: 15)

    /// Marks `range` as one span of `kind` (the B tag's index; its I tag follows).
    private static func markSpan(_ rows: inout [CleanupV3Logits], _ range: Range<Int>, kind: Int) {
        for index in range {
            rows[index].span = [Float](repeating: 0, count: 11)
            rows[index].span[index == range.lowerBound ? kind : kind + 1] = 20
        }
    }

    func testTailTerminalMigrationAndSurfaceMasksAreDeltaOnly() throws {
        let fillerTail: (inout [CleanupV3Logits]) -> Void = { rows in
            rows[2].action = Self.zeros15
            rows[2].action[3] = 20
        }
        var config = try Self.testConfig()
        config.punctPair.bias[3] = 20
        XCTAssertEqual(try Self.rendered("Ship it, uh.  ", config: config, logits: fillerTail), "Ship it.  ")

        // A colon is not an allowed Qwen seam edit, even with dominant logits.
        config.punctPair.bias[3] = 0
        config.punctPair.bias[6] = 40
        XCTAssertEqual(try Self.rendered("Ship it, uh.  ", config: config, logits: fillerTail), "Ship it,  ")

        // Parakeet can punctuate an unpunctuated gap, not overwrite a raw comma.
        config.punctPair.bias[6] = 0
        config.punctPair.bias[3] = 20
        XCTAssertEqual(try Self.rendered("We can, ship", config: config, asr: .parakeet) { _ in }, "We. can, ship.")
    }

    func testPunctuatedASRRepairsRawClauseMarksWithItsOwnThreshold() throws {
        for asr in [CleanupV3Asr.qwen3, .apple] {
            for (raw, edit, caseAt, caseEdit, expected) in [
                ("It runs. For an hour", 1, 2, 2, "It runs for an hour"),
                ("An hour, maybe later", 3, 2, 1, "An hour. Maybe later"),
                ("It runs. for an hour", 2, 0, 0, "It runs, for an hour"),
            ] {
                var config = try Self.testConfig()
                config.punctPair.bias[edit] = 20
                let output = try Self.rendered(raw, config: config, asr: asr) { rows in
                    rows[caseAt].casing = [Float](repeating: 0, count: 4)
                    rows[caseAt].casing[caseEdit] = 20
                }
                XCTAssertEqual(output, expected, raw)
                // Lower confidence must retain the recognizer's punctuation.
                config.punctPair.bias[edit] = 2
                XCTAssertEqual(try Self.rendered(raw, config: config, asr: asr) { _ in }, raw, raw)
            }
            var config = try Self.testConfig()
            config.punctPair.bias[3] = 20
            XCTAssertEqual(try Self.rendered("plain words stay", config: config, asr: asr) { _ in }, "plain words stay")
        }
        XCTAssertEqual(try Self.testConfig().decode.minNonseamPunctEditProb, 0.85)
        XCTAssertThrowsError(try CleanupV3Config.parse(
            Self.fixtureJSON().replacingOccurrences(
                of: "\"min_punct_edit_prob\": 0.5", with: "\"min_punct_edit_prob\": 0.5, \"min_nonseam_punct_edit_prob\": 1.1"
            )
        ))
    }

    func testIntegerSeamPunctuationIsEditableButStructuredTokensAreLocked() throws {
        var config = try Self.testConfig()
        config.punctPair.bias[4] = 20
        for (word, expected) in [
            ("1800,", "1800?"),
            ("2026.", "2026?"),
            ("3.14,", "3.14,"),
            ("v3.6,", "v3.6,"),
            ("useState,", "useState,"),
            ("main.rs,", "main.rs,"),
            ("a_b,", "a_b,"),
            ("a-b,", "a-b,"),
            ("x@y.test,", "x@y.test,"),
        ] {
            let output = try Self.rendered("\(word) uh", config: config) { rows in
                rows[1].action = Self.zeros15
                rows[1].action[3] = 20
            }
            XCTAssertEqual(output, expected, word)
        }
    }

    func testV3FormatsAnchoredClocksWithoutChangingOtherWhitespace() throws {
        var config = try Self.testConfig()
        config.punctPair.bias[0] = 20
        XCTAssertEqual(
            try Self.rendered("  at 1800\tand from 9 to 17, 30 local  ", config: config) { _ in },
            "  at 18:00\tand from 9:00 to 17:30 local  "
        )
    }

    func testITNOutputsLockCasingAndPunctuation() throws {
        for (raw, kind, expected) in [
            ("use state", 7, "useState"),
            ("priya at example dot com", 3, "priya@example.com"),
            ("foo underscore bar", 7, "foo_bar"),
        ] {
            for caseEdit in [1, 3] {
                let output = try Self.rendered(raw, config: Self.testConfig()) { rows in
                    Self.markSpan(&rows, 0..<rows.count, kind: kind)
                    rows[0].casing = [Float](repeating: 0, count: 4)
                    rows[0].casing[caseEdit] = 20
                }
                XCTAssertEqual(output, expected, "\(raw) \(caseEdit)")
            }
        }
    }

    func testEOSCannotAddLayoutAndCJKPunctuationIsLocked() throws {
        for edit in [7, 8] {
            var config = try Self.testConfig()
            config.punctPair.bias[edit] = 30
            let output = try Self.rendered("hello uh", config: config, asr: .parakeet) { rows in
                rows[1].action = Self.zeros15
                rows[1].action[3] = 20
            }
            XCTAssertEqual(output, "hello")
        }
        var config = try Self.testConfig()
        config.punctPair.bias[3] = 30
        XCTAssertEqual(try Self.rendered("中文。", config: config, asr: .parakeet) { _ in }, "中文。")
    }

    func testRenderGuardsITNTimePartialNumbersOrdinalsAndDotProducts() throws {
        var config = try Self.testConfig()
        config.punctPair.bias[0] = 20
        for (raw, kind, range, expected) in [
            ("Schema migration, ten thirteen.", 1, 2..<4, "Schema migration, ten thirteen."),
            ("Meet at ten thirteen.", 1, 2..<4, "Meet at 10:13."),
            ("If you are one hundred percent sure", 1, 3..<4, "If you are one hundred percent sure"),
            ("If you are one hundred percent sure", 1, 3..<6, "If you are 100% sure"),
            ("Whereas the second one works", 1, 2..<3, "Whereas the second one works"),
            ("Multiply by vector dot product.", 7, 2..<5, "Multiply by vector dot product."),
            ("Why dot products measure similarity", 7, 1..<3, "Why dot products measure similarity"),
            ("Load dot env first", 7, 1..<3, "Load .env first"),
        ] {
            let output = try Self.rendered(raw, config: config) { Self.markSpan(&$0, range, kind: kind) }
            XCTAssertEqual(output, expected, "\(raw) (\(range))")
        }
    }

    // MARK: - HexPipeline and the tagger (Hex's DictationControllerTests)

    private final class ScorerCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [(words: [String], asr: CleanupV3Asr, casual: Bool)] = []

        func record(_ words: [String], _ asr: CleanupV3Asr, _ casual: Bool) {
            lock.withLock { calls.append((words, asr, casual)) }
        }

        var all: [(words: [String], asr: CleanupV3Asr, casual: Bool)] {
            lock.withLock { calls }
        }
    }

    /// `HexPipeline.run` hands the tagger what Hex's DictationController passed it: the speech
    /// engine's family, the style and the custom vocabulary as protected terms. With Clean up
    /// what I say off, in Verbatim or in another language it never runs.
    func testPipelinePassesTheEngineFamilyStyleAndTermsToTheTaggerAndHonorsTheSwitch() async throws {
        let config = try Self.testConfig()
        let calls = ScorerCalls()
        // Deletes "Um" and "Priya" as fillers: the listed name is protected and must stay
        // ("CloudSync" would stay anyway, as an identifier with inner capitals).
        let tagger = CleanupV3Engine(scorer: { words, asr, casual in
            calls.record(words, asr, casual)
            var logits = Self.keepLogits(count: words.count)
            for (index, word) in words.enumerated() where word == "Um" || word == "Priya" {
                logits[index].action[0] = 0
                logits[index].action[3] = 20
            }
            return (logits, config)
        }, budget: 5)
        let heard = "Um switch to cloud sync for priya"
        func run(
            _ engine: SpeechEngineKind, _ style: DictationStyle, cleanUp: Bool = true, language: String = "en-US"
        ) async -> PipelineOutput {
            let preferences = DictationPreferences(style: style, cleanUp: cleanUp, vocabulary: ["CloudSync", "Priya"])
            return await HexPipeline(preferences: preferences, language: language)
                .run(heard, engine: engine, tagger: tagger)
        }

        let casual = await run(.parakeetV2, .casual)
        XCTAssertTrue(casual.taggerRan)
        XCTAssertFalse(casual.tagged.contains("Um"), casual.tagged)
        XCTAssertTrue(casual.tagged.contains("Priya"), casual.tagged)
        XCTAssertEqual(casual.text, "switch to CloudSync for Priya")
        XCTAssertEqual(calls.all.last?.words, ["Um", "switch", "to", "CloudSync", "for", "Priya"])
        XCTAssertEqual(calls.all.last?.asr, .parakeet)
        XCTAssertEqual(calls.all.last?.casual, true)

        let polished = await run(.appleSpeech, .polished)
        XCTAssertTrue(polished.taggerRan)
        XCTAssertEqual(calls.all.last?.asr, .apple)
        XCTAssertEqual(calls.all.last?.casual, false)
        XCTAssertTrue(polished.text.contains("CloudSync for Priya"), polished.text)

        _ = await run(.parakeetV2, .notes)
        XCTAssertEqual(calls.all.last?.asr, .parakeet)
        XCTAssertEqual(calls.all.last?.casual, false)
        XCTAssertEqual(calls.all.count, 3)

        let off = await run(.parakeetV2, .casual, cleanUp: false)
        XCTAssertFalse(off.taggerRan)
        XCTAssertEqual(off.text, "switch to CloudSync for Priya")
        let verbatim = await run(.parakeetV2, .verbatim)
        XCTAssertFalse(verbatim.taggerRan)
        let spanish = await run(.appleSpeech, .polished, language: "es-ES")
        XCTAssertFalse(spanish.taggerRan)
        XCTAssertEqual(calls.all.count, 3, "off, Verbatim and Spanish never run the English tagger")
    }

    /// Clean up what I say runs only while it is on, and Verbatim keeps the model's words.
    func testCleanupTaggerRunsOnlyWhileOnAndSkipsVerbatim() async {
        let spoken = "Let's ship it Tuesday, no wait, Thursday."
        var inputs: [String] = []
        for (style, enabled, expectedCleans, said) in [
            (DictationStyle.polished, false, 0, "Let's ship it Tuesday, no wait, Thursday."),
            (.polished, true, 1, "Let's ship it Thursday."),
            (.verbatim, true, 1, "Let's ship it Tuesday, no wait, Thursday."),
        ] {
            let stages = await HexPipeline(style: style, language: "en-US", cleanupTagger: enabled).run(spoken) { text in
                inputs.append(text)
                return text.replacingOccurrences(of: "Tuesday, no wait, ", with: "")
            }
            XCTAssertEqual(inputs.count, expectedCleans)
            XCTAssertEqual(
                stages.formatted,
                TranscriptFormatter.format(said, style: style),
                "\(style), cleanup \(enabled ? "on" : "off")"
            )
        }
        XCTAssertEqual(inputs, [spoken])
    }

    /// Until the model is on the device the tagger answers nothing, so every style and
    /// Lowercase come out as the deterministic steps write them, with Clean up what I say off
    /// and on. A model folder named by an override never downloads.
    func testWithoutItsModelTheTaggerLeavesTheDeterministicText() async throws {
        let empty = try Self.tempDir("empty-cleanup")
        defer { try? FileManager.default.removeItem(at: empty) }
        let unloaded = CleanupV3Engine(
            directory: empty,
            modelsDirectory: empty,
            usesDefaultDirectory: false,
            observeMemoryWarnings: false
        )
        let heard = "Um, buy milk. Call the dentist about the iphone, no wait, the ipad."
        var outputs: [String] = []
        for (cleanup, lower) in [(false, false), (true, false), (false, true)] {
            for style in DictationStyle.allCases {
                let preferences = DictationPreferences(
                    style: style, cleanUp: cleanup, vocabulary: ["iPhone", "iPad"], lowercase: lower
                )
                let output = await HexPipeline(preferences: preferences).run(heard, engine: .parakeetV2, tagger: unloaded)
                XCTAssertFalse(output.taggerRan)
                let deterministic = await HexPipeline(
                    style: style,
                    language: "en-US",
                    vocabulary: ["iPhone", "iPad"],
                    lowercase: lower,
                    cleanupTagger: cleanup
                ).run(heard).formatted
                XCTAssertEqual(output.text, deterministic, "\(style), cleanup \(cleanup), lowercase \(lower)")
                outputs.append(output.text)
            }
        }
        XCTAssertEqual(outputs.prefix(4), [
            "Buy milk. Call the dentist about the iPhone, no wait, the iPad.",
            "buy milk. call the dentist about the iPhone, no wait, the iPad",
            "- Buy milk\n- Call the dentist about the iPhone, no wait, the iPad",
            "Um, buy milk. Call the dentist about the iPhone, no wait, the iPad.",
        ])
        XCTAssertEqual(outputs.suffix(4), [
            "buy milk. call the dentist about the iphone, no wait, the ipad.",
            "buy milk. call the dentist about the iphone, no wait, the ipad",
            "- buy milk\n- call the dentist about the iphone, no wait, the ipad",
            "um, buy milk. call the dentist about the iphone, no wait, the ipad.",
        ])
        for start in stride(from: 0, to: outputs.count, by: 4) {
            XCTAssertEqual(Set(outputs[start..<start + 4]).count, 4, "every style differs")
        }
        XCTAssertEqual(unloaded.download.current, .notDownloaded(waitingFor: nil))
    }

    /// A microphone test reads the same whichever model wrote it: Parakeet writes "Test 1, 2, 3",
    /// Apple's SpeechTranscriber "Test one, 2, 3." and DictationTranscriber "Test 123", in every
    /// style and with Lowercase, with Format lists on (TestFlight, Nov 20: "Test three." in the
    /// keyboard, "test 123" in the app).
    func testACountReadsTheSameFromEverySpeechModel() async {
        var outputs: [String] = []
        for lower in [false, true] {
            for style in [DictationStyle.polished, .casual, .notes] {
                let pipeline = HexPipeline(style: style, language: "en-US", lowercase: lower, formatLists: true)
                let parakeet = await pipeline.run("Test 1, 2, 3").formatted
                for heard in ["Test one, 2, 3.", "Test 123"] {
                    let other = await pipeline.run(heard).formatted
                    XCTAssertEqual(other, parakeet, "\(heard), \(style), lowercase \(lower)")
                }
                outputs.append(parakeet)
            }
        }
        XCTAssertEqual(outputs, ["Test 1, 2, 3.", "test 1, 2, 3", "Test 1, 2, 3", "test 1, 2, 3.", "test 1, 2, 3", "test 1, 2, 3"])
    }

    /// The 30 MB cleanup model downloads by itself only on an unmetered connection, so a
    /// cellular-only iPhone opts in once (`HexModels.allowsCellular`) and still gets it.
    func testCellularOptInLetsTheCleanupModelDownloadOnAnyConnection() async {
        XCTAssertFalse(HexModels.allowsCellular, "Wi-Fi first")
        HexModels.allowsCellular = true
        defer { HexModels.allowsCellular = false }
        let mayDownload = await HexModels.mayDownload()
        XCTAssertTrue(mayDownload)

        XCTAssertTrue(HexModels.isUnmetered(satisfied: true, expensive: false, constrained: false, cellular: false))
        XCTAssertFalse(HexModels.isUnmetered(satisfied: true, expensive: true, constrained: false, cellular: false), "a personal hotspot")
        XCTAssertFalse(HexModels.isUnmetered(satisfied: true, expensive: false, constrained: true, cellular: false), "Low Data Mode")
        XCTAssertFalse(HexModels.isUnmetered(satisfied: true, expensive: false, constrained: false, cellular: true))
        XCTAssertFalse(HexModels.isUnmetered(satisfied: false, expensive: false, constrained: false, cellular: false), "offline")
    }

    // MARK: - Opt-in: the real CleanupTaggerV3.1

    /// The engine on `HEX_CLEANUP_MODEL_DIR`'s model (`TEST_RUNNER_HEX_CLEANUP_MODEL_DIR` for
    /// xcodebuild), loaded through `prepare`.
    private static func realModel(observeMemoryWarnings: Bool = false) async throws -> CleanupV3Engine {
        guard let folder = ProcessInfo.processInfo.environment["HEX_CLEANUP_MODEL_DIR"], !folder.isEmpty else {
            throw XCTSkip("set HEX_CLEANUP_MODEL_DIR to the cleanup-v3 folder of HexCleanupTagger-3-macos.zip")
        }
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        let engine = CleanupV3Engine(
            directory: directory,
            modelsDirectory: directory.deletingLastPathComponent(),
            usesDefaultDirectory: false,
            observeMemoryWarnings: observeMemoryWarnings
        )
        XCTAssertEqual(engine.download.current, .downloaded)
        let started = ContinuousClock.now
        engine.prepare()
        for await state in engine.download.updates() {
            if state == .ready { break }
            if case .failed(let message) = state {
                XCTFail(message)
                break
            }
        }
        print("HEX-CLEANUP-REAL load=\(ContinuousClock.now - started)")
        return engine
    }

    #if canImport(UIKit)
    /// iOS frees the tagger on a memory warning, and the next dictation loads it again within
    /// its budget. Opt-in: `HEX_CLEANUP_MODEL_DIR`.
    func testRealModelUnloadsOnAMemoryWarning() async throws {
        let engine = try await Self.realModel(observeMemoryWarnings: true)
        XCTAssertEqual(engine.download.current, .ready)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        for await state in engine.download.updates() where state == .downloaded {
            break
        }
        let again = await engine.clean("We can, uh, ship today.", asr: .parakeet)
        XCTAssertNotNil(again, "a reload fits Hex's one-second loading budget")
        XCTAssertEqual(engine.download.current, .ready)
    }
    #endif

    /// The published schema-3 bundle loads and renders through the live path (desktop Hex's
    /// `real_v3_bundle_loads_and_renders_on_both_backends`, Core ML only here): five inputs across
    /// three ASR policies and both styles, each within a one-second deadline. Opt-in:
    /// `HEX_CLEANUP_MODEL_DIR` names the model's folder (`cleanup-v3/`).
    func testRealBundleLoadsAndRenders() async throws {
        let engine = try await Self.realModel()
        let terms = ["useState", "CloudSync"]
        var changed = 0
        for asr in [CleanupV3Asr.qwen3, .parakeet, .apple] {
            for casual in [false, true] {
                for text in [
                    "We can, uh, ship today.",
                    "Keep useState and --no-verify unchanged.",
                    "Let's meet at 1830.",
                    "Send the report on Tuesday, no wait, Wednesday.",
                    "Switch the Cloud sync client.",
                ] {
                    let rendered = await engine.clean(
                        text, asr: asr, style: casual ? .casual : .polished, protectedTerms: terms, within: 1
                    )
                    let output = try XCTUnwrap(rendered, "\(asr.name) casual=\(casual): \(text)")
                    XCTAssertFalse(output.isEmpty)
                    if text.contains("useState") {
                        XCTAssertEqual(output, text)
                    }
                    changed += output != text ? 1 : 0
                    print("HEX-CLEANUP-REAL \(asr.name) casual=\(casual): \(text.debugDescription) -> \(output.debugDescription)")
                }
            }
        }
        XCTAssertGreaterThan(changed, 0, "the real model must exercise edits, not only KEEP")

        // Term's bench clip as Parakeet heard it: Hex iOS's renderer wrote "Okay, So In OMPA, …".
        let bench = "Okay, so in OMPA, open app slash sources slash voice slash dictation dot swift and tell me what the stop function does."
        for asr in [CleanupV3Asr.parakeet, .apple, .qwen3] {
            let cleaned = await engine.clean(bench, asr: asr, protectedTerms: ["omp"], within: 1)
            let output = try XCTUnwrap(cleaned, asr.name)
            XCTAssertTrue(output.hasPrefix("Okay, so in OMPA, open "), "\(asr.name): \(output)")
            print("HEX-CLEANUP-REAL bench \(asr.name): \(output.debugDescription)")
        }

        // Unloaded (a memory warning), the next dictation loads it again within its budget.
        await withCheckedContinuation { continuation in engine.unload { continuation.resume() } }
        XCTAssertEqual(engine.download.current, .downloaded)
        let started = ContinuousClock.now
        let reloaded = await engine.clean("We can, uh, ship today.", asr: .parakeet)
        XCTAssertNotNil(reloaded, "a reload fits Hex's one-second loading budget")
        XCTAssertEqual(engine.download.current, .ready)
        print("HEX-CLEANUP-REAL reload+clean=\(ContinuousClock.now - started) -> \(reloaded.debugDescription)")
    }

    /// Three dictations through `HexPipeline.run` with the real tagger, as Parakeet V2 writes
    /// them: a self-correction with fillers, a spoken list, and made-up names: one heard with its
    /// commonest spelling (a sound-alike), one in lowercase, and a lowercase tool heard in capitals.
    /// Opt-in: `HEX_CLEANUP_MODEL_DIR`.
    func testRealTaggerThroughThePipeline() async throws {
        let tagger = try await Self.realModel()
        let vocabulary = ["Brindle", "pnpm", "Orbitra", "Zentrix", "Tamsin", "Corwyn"]
        let preferences = DictationPreferences(vocabulary: vocabulary)
        let names = "Tell Corwin that Brindle is synced, ask Tamsin to check the Orbitra build on zentrix, and um have someone review the PNPM changes."
        for heard in [
            "Um, so I think we should, uh, send the report on Tuesday, no wait, Wednesday, and you know loop in the whole team.",
            "Okay, for tomorrow, first call the bank, second pay the rent, third pick up the dry cleaning.",
            names,
        ] {
            let output = await HexPipeline(preferences: preferences).run(heard, engine: .parakeetV2, tagger: tagger)
            XCTAssertTrue(output.taggerRan, heard)
            print("""
            HEX-CLEANUP-PIPELINE pipeline=\(String(format: "%.1f", output.cleanupSeconds * 1000)) ms
              heard:  \(output.heard)
              tagged: \(output.tagged)
              text:   \(output.text.debugDescription)
            """)
        }
        let spelled = await HexPipeline(preferences: preferences).run(names, engine: .parakeetV2, tagger: tagger)
        for term in ["Corwyn", "Brindle", "Tamsin", "Orbitra", "Zentrix", "pnpm"] {
            XCTAssertTrue(spelled.text.contains(term), "\(term): \(spelled.text)")
        }
        XCTAssertFalse(spelled.text.contains("Corwin"), spelled.text)
    }

    /// The release as an app gets it: `prepare` downloads HexCleanupTagger-3-macos.zip into
    /// the models folder, checks its pinned size and SHA-256, unpacks, compiles and loads it,
    /// and the state follows. Opt-in: `HEX_CLEANUP_DOWNLOAD_DIR` names an empty models folder;
    /// the model stays in its `cleanup-v3/` for `HEX_CLEANUP_MODEL_DIR`.
    func testReleaseDownloadsVerifiesCompilesAndLoads() async throws {
        guard let path = ProcessInfo.processInfo.environment["HEX_CLEANUP_DOWNLOAD_DIR"], !path.isEmpty else {
            throw XCTSkip("set HEX_CLEANUP_DOWNLOAD_DIR to an empty models folder")
        }
        let models = URL(fileURLWithPath: path, isDirectory: true)
        let folder = models.appendingPathComponent(CleanupV3ModelStore.taggerV3MacOS.root, isDirectory: true)
        let engine = CleanupV3Engine(
            directory: folder,
            modelsDirectory: models,
            usesDefaultDirectory: true,
            observeMemoryWarnings: false
        )
        XCTAssertEqual(engine.download.current, .notDownloaded(waitingFor: nil))
        let started = ContinuousClock.now
        var downloaded: Int64 = 0
        var prepared = false
        engine.prepare()
        for await state in engine.download.updates() {
            switch state {
            case .notDownloaded(waitingFor: .wifi):
                XCTFail("this connection is metered")
            case .downloading(let received, let total):
                XCTAssertEqual(total, CleanupV3ModelStore.taggerV3MacOS.bytes)
                downloaded = received
            case .preparing:
                prepared = true
            case .failed(let message), .unavailable(let message):
                XCTFail(message)
            case .notDownloaded, .downloaded, .ready:
                break
            }
            if state == .ready || state == .notDownloaded(waitingFor: .wifi) { break }
            if case .failed = state { break }
            if case .unavailable = state { break }
        }
        XCTAssertEqual(downloaded, CleanupV3ModelStore.taggerV3MacOS.bytes)
        XCTAssertTrue(prepared)
        XCTAssertTrue(CleanupV3ModelStore.isInstalled(in: folder, requirePin: true))
        let contents = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertTrue(contents.contains { $0.hasPrefix("CleanupTaggerV3.") && $0.hasSuffix(".mlmodelc") }, "\(contents)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: CleanupV3ModelStore.taggerV3MacOS.partialURL(in: models).path))
        print("HEX-CLEANUP-DOWNLOAD ready after \(ContinuousClock.now - started): \(contents.sorted())")
    }
}
