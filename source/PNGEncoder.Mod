MODULE PNGEncoder;
IMPORT SYSTEM, Codecs, Files, Raster, Streams, Zlib, Zip, ZlibDeflate, ZlibBuffers;

VAR
	crcTable : ARRAY 256 OF SIGNED32;

CONST
	DeflateBufSize = 65536;
	IDATChunkSize = 32768;

PROCEDURE InitCRC32;
VAR n, k: SIGNED32; c: SET32;
BEGIN
	FOR n := 0 TO 255 DO
		c := SET32(n);
		FOR k := 0 TO 7 DO
			IF ODD(SIGNED32(c)) THEN c := SET32(0EDB88320H) / LSH(c, -1)
			ELSE c := LSH(c, -1)
			END
		END;
		crcTable[n] := SIGNED32(c)
	END;
END InitCRC32;

PROCEDURE PutBE32(VAR a : ARRAY OF CHAR; ofs : SIZE; v : SIGNED32);
BEGIN
	a[ofs] := CHR(ASH(v, -24) MOD 100H);
	a[ofs+1] := CHR(ASH(v, -16) MOD 100H);
	a[ofs+2] := CHR(ASH(v, -8) MOD 100H);
	a[ofs+3] := CHR(v MOD 100H)
END PutBE32;

PROCEDURE CRC32Bytes(crc : SIGNED32; CONST b : ARRAY OF CHAR; ofs, len : SIZE) : SIGNED32;
VAR i : SIZE; idx : SIGNED32;
BEGIN
	FOR i := ofs TO ofs + len - 1 DO
		idx := SIGNED32(SET32(crc) / SET32(ORD32(b[i]))) MOD 256;
		crc := SIGNED32(SET32(crcTable[idx]) / LSH(SET32(crc), -8))
	END;
	RETURN crc
END CRC32Bytes;

PROCEDURE PaethPredictor(a, b, c : SIGNED32) : SIGNED32;
VAR p, pa, pb, pc : SIGNED32;
BEGIN
	p := a + b - c;
	pa := ABS(p - a);
	pb := ABS(p - b);
	pc := ABS(p - c);
	IF (pa <= pb) & (pa <= pc) THEN RETURN a
	ELSIF pb <= pc THEN RETURN b
	ELSE RETURN c
	END
END PaethPredictor;

PROCEDURE ChooseFilter(CONST row, prior : ARRAY OF CHAR; bpp, ls : SIGNED32) : SIGNED32;
VAR f, i, sum, bestSum, bestF, leftVal, upVal, upLeftVal, pred : SIGNED32;
BEGIN
	bestF := 0; bestSum := MAX(SIGNED32);
	FOR f := 0 TO 4 DO
		sum := 0;
		FOR i := 1 TO ls DO
			CASE f OF
				| 0:
					INC(sum, ABS(ORD(row[i])))
				| 1:
					IF i > bpp THEN leftVal := ORD(row[i-bpp]) ELSE leftVal := 0 END;
					INC(sum, ABS(ORD(row[i]) - leftVal))
				| 2:
					INC(sum, ABS(ORD(row[i]) - ORD(prior[i])))
				| 3:
					IF i > bpp THEN leftVal := ORD(row[i-bpp]) ELSE leftVal := 0 END;
					upVal := ORD(prior[i]);
					INC(sum, ABS(ORD(row[i]) - ((leftVal + upVal) DIV 2)))
				| 4:
					IF i > bpp THEN
						leftVal := ORD(row[i-bpp]);
						upLeftVal := ORD(prior[i-bpp])
					ELSE
						leftVal := 0;
						upLeftVal := 0
					END;
					upVal := ORD(prior[i]);
					pred := PaethPredictor(leftVal, upVal, upLeftVal);
					INC(sum, ABS(ORD(row[i]) - pred))
			END
		END;
		IF sum < bestSum THEN bestSum := sum; bestF := f END
	END;
	RETURN bestF
END ChooseFilter;

PROCEDURE ApplyFilter(filter : SIGNED32; VAR row : ARRAY OF CHAR; CONST prior : ARRAY OF CHAR; bpp, ls : SIGNED32);
VAR i, leftVal, upVal, upLeftVal, pred : SIGNED32;
BEGIN
	FOR i := ls TO 1 BY -1 DO
		CASE filter OF
			| 0:
			| 1:
				IF i > bpp THEN leftVal := ORD(row[i-bpp]) ELSE leftVal := 0 END;
				row[i] := CHR((ORD(row[i]) - leftVal) MOD 256)
			| 2:
				upVal := ORD(prior[i]);
				row[i] := CHR((ORD(row[i]) - upVal) MOD 256)
			| 3:
				IF i > bpp THEN leftVal := ORD(row[i-bpp]) ELSE leftVal := 0 END;
				upVal := ORD(prior[i]);
				pred := (leftVal + upVal) DIV 2;
				row[i] := CHR((ORD(row[i]) - pred) MOD 256)
			| 4:
				IF i > bpp THEN
					leftVal := ORD(row[i-bpp]);
					upLeftVal := ORD(prior[i-bpp])
				ELSE
					leftVal := 0;
					upLeftVal := 0
				END;
				upVal := ORD(prior[i]);
				pred := PaethPredictor(leftVal, upVal, upLeftVal);
				row[i] := CHR((ORD(row[i]) - pred) MOD 256)
		END
	END
END ApplyFilter;

PROCEDURE FlushFullIDATChunk(VAR idatBuf : ARRAY OF CHAR;
							 out : Streams.Writer; VAR dcrc : SIGNED32; u : ARRAY OF CHAR);
BEGIN
	PutBE32(u, 0, IDATChunkSize);
	out.Bytes(u, 0, 4);
	out.Bytes("IDAT", 0, 4);
	dcrc := CRC32Bytes(-1, "IDAT", 0, 4);
	out.Bytes(idatBuf, 0, IDATChunkSize);
	dcrc := CRC32Bytes(dcrc, idatBuf, 0, IDATChunkSize);
	PutBE32(u, 0, SIGNED32(SET32(dcrc) / SET32(-1)));
	out.Bytes(u, 0, 4)
END FlushFullIDATChunk;

PROCEDURE WriteIDATData(VAR idatBuf : ARRAY OF CHAR; VAR idatLen : SIGNED32;
						CONST data : ARRAY OF CHAR; ofs, len : SIZE;
						out : Streams.Writer; VAR dcrc : SIGNED32; u : ARRAY OF CHAR);
VAR remaining, space : SIZE;
BEGIN
	remaining := len;
	WHILE remaining > 0 DO
		space := IDATChunkSize - idatLen;
		IF space > remaining THEN space := remaining END;
		SYSTEM.MOVE(ADDRESSOF(data[ofs]), ADDRESSOF(idatBuf[idatLen]), space);
		INC(idatLen, space(SIGNED32));
		INC(ofs, space);
		DEC(remaining, space);
		IF idatLen = IDATChunkSize THEN
			FlushFullIDATChunk(idatBuf, out, dcrc, u);
			idatLen := 0
		END
	END
END WriteIDATData;

PROCEDURE CloseIDAT(VAR idatBuf : ARRAY OF CHAR; idatLen : SIGNED32;
						 out : Streams.Writer; VAR dcrc : SIGNED32; u : ARRAY OF CHAR);
BEGIN
	IF idatLen > 0 THEN
		PutBE32(u, 0, idatLen);
		out.Bytes(u, 0, 4);
		out.Bytes("IDAT", 0, 4);
		dcrc := CRC32Bytes(-1, "IDAT", 0, 4);
		out.Bytes(idatBuf, 0, idatLen);
		dcrc := CRC32Bytes(dcrc, idatBuf, 0, idatLen);
		PutBE32(u, 0, SIGNED32(SET32(dcrc) / SET32(-1)));
		out.Bytes(u, 0, 4)
	END
END CloseIDAT;

PROCEDURE FlushDeflateOutput(VAR zstream : ZlibDeflate.Stream; VAR zbuf : ARRAY OF CHAR;
							 VAR idatBuf : ARRAY OF CHAR; VAR idatLen : SIGNED32;
							 out : Streams.Writer; VAR dcrc : SIGNED32; u : ARRAY OF CHAR);
VAR written : SIZE;
BEGIN
	written := DeflateBufSize - zstream.out.avail;
	IF written > 0 THEN
		WriteIDATData(idatBuf, idatLen, zbuf, 0, written, out, dcrc, u);
		ZlibBuffers.Rewrite(zstream.out)
	END
END FlushDeflateOutput;

PROCEDURE WriteTRNS(trnsR, trnsG, trnsB : SIGNED32; out : Streams.Writer);
VAR u : ARRAY 4 OF CHAR; b : ARRAY 6 OF CHAR; crc : SIGNED32;
BEGIN
	PutBE32(u, 0, 6);
	out.Bytes(u, 0, 4);
	out.Bytes("tRNS", 0, 4);

	b[0] := CHR(0); b[1] := CHR(trnsR);
	b[2] := CHR(0); b[3] := CHR(trnsG);
	b[4] := CHR(0); b[5] := CHR(trnsB);
	out.Bytes(b, 0, 6);

	crc := CRC32Bytes(-1, "tRNS", 0, 4);
	crc := CRC32Bytes(crc, b, 0, 6);
	PutBE32(u, 0, SIGNED32(SET32(crc) / SET32(-1)));
	out.Bytes(u, 0, 4)
END WriteTRNS;

PROCEDURE WritePNG*(img : Raster.Image; out : Streams.Writer) : BOOLEAN;
VAR
	pix, row, prior : POINTER TO ARRAY OF CHAR;
	filtered : POINTER TO ARRAY OF CHAR;
	zbuf, idatBuf : POINTER TO ARRAY OF CHAR;
	fmt : Raster.Format; mode : Raster.Mode;
	x, y, i : SIZE;
	b : ARRAY 4096 OF CHAR; u : ARRAY 4 OF CHAR; hdr : ARRAY 13 OF CHAR;
	adler, dcrc, crc, v, a : SIGNED32;
	rowLen, idatLen, bpp, ls, filter : SIGNED32;
	zstream : ZlibDeflate.Stream;
	allOpaque, hasSingleTransparentColor : BOOLEAN;
	trnsR, trnsG, trnsB : SIGNED32;
	firstTransparent : BOOLEAN;
	temp : POINTER TO ARRAY OF CHAR;
	done : BOOLEAN;
BEGIN
	IF (img = NIL) OR (img.width = 0) OR (img.height = 0) OR (out = NIL) THEN RETURN FALSE END;

	NEW(pix, img.width * 4);
	IF pix = NIL THEN RETURN FALSE END;

	allOpaque := TRUE;
	hasSingleTransparentColor := FALSE;
	firstTransparent := TRUE;
	trnsR := 0; trnsG := 0; trnsB := 0;

	fmt := Raster.BGRA8888;
	Raster.InitMode(mode, Raster.srcCopy);
	FOR y := 0 TO img.height - 1 DO
		Raster.GetPixels(img, 0, y, img.width, fmt, pix^, 0, mode);
		FOR x := 0 TO img.width - 1 DO
			a := ORD32(pix[x*4+3]);
			IF a # 255 THEN
				allOpaque := FALSE;
				IF a = 0 THEN
					IF firstTransparent THEN
						trnsR := ORD32(pix[x*4+2]);
						trnsG := ORD32(pix[x*4+1]);
						trnsB := ORD32(pix[x*4]);
						firstTransparent := FALSE;
						hasSingleTransparentColor := TRUE
					ELSE
						IF (trnsR # ORD32(pix[x*4+2])) OR
						   (trnsG # ORD32(pix[x*4+1])) OR
						   (trnsB # ORD32(pix[x*4])) THEN
							hasSingleTransparentColor := FALSE
						END
					END
				ELSE
					hasSingleTransparentColor := FALSE
				END
			END
		END
	END;

	IF hasSingleTransparentColor THEN
		FOR y := 0 TO img.height - 1 DO
			Raster.GetPixels(img, 0, y, img.width, fmt, pix^, 0, mode);
			FOR x := 0 TO img.width - 1 DO
				IF (ORD32(pix[x*4+3]) = 255) & (ORD32(pix[x*4+2]) = trnsR)
					& (ORD32(pix[x*4+1]) = trnsG) & (ORD32(pix[x*4]) = trnsB) THEN
					hasSingleTransparentColor := FALSE
				END
			END
		END
	END;

	IF allOpaque OR hasSingleTransparentColor THEN
		bpp := 3  (* RGB *)
	ELSE
		bpp := 4  (* RGBA *)
	END;

	ls := img.width(SIGNED32) * bpp;
	rowLen := ls + 1;

	NEW(row, rowLen);
	NEW(prior, rowLen);
	NEW(filtered, rowLen);
	NEW(zbuf, DeflateBufSize);
	NEW(idatBuf, IDATChunkSize);


	FOR i := 0 TO rowLen - 1 DO prior[i] := 0X END;

	ZlibDeflate.Open(zstream, Zip.DefaultCompression, Zip.DefaultStrategy, FALSE);
	IF zstream.res # ZlibDeflate.Ok THEN RETURN FALSE END;
	ZlibBuffers.Init(zstream.out, zbuf^, 0, DeflateBufSize, DeflateBufSize);

	(* PNG signature *)
	out.Char(89X); out.Bytes("PNG", 0, 3);
	out.Char(0DX); out.Char(0AX); out.Char(1AX); out.Char(0AX);

	(* IHDR *)
	v := img.width(SIGNED32); PutBE32(hdr, 0, v);
	v := img.height(SIGNED32); PutBE32(hdr, 4, v);
	hdr[8] := 08X;
	IF allOpaque OR hasSingleTransparentColor THEN
		hdr[9] := 02X  (* RGB *)
	ELSE
		hdr[9] := 06X  (* RGBA *)
	END;
	hdr[10] := 0X; hdr[11] := 0X; hdr[12] := 0X;
	crc := CRC32Bytes(-1, "IHDR", 0, 4);
	crc := CRC32Bytes(crc, hdr, 0, 13);
	PutBE32(u, 0, 13); out.Bytes(u, 0, 4);
	out.Bytes("IHDR", 0, 4); out.Bytes(hdr, 0, 13);
	PutBE32(u, 0, SIGNED32(SET32(crc) / SET32(-1)));
	out.Bytes(u, 0, 4);

	IF hasSingleTransparentColor THEN
		WriteTRNS(trnsR, trnsG, trnsB, out)
	END;

	idatLen := 0;
	dcrc := 0;

	(* Zlib header *)
	b[0] := 78X; b[1] := 9CX;
	WriteIDATData(idatBuf^, idatLen, b, 0, 2, out, dcrc, u);

	adler := 1;
	FOR y := 0 TO img.height - 1 DO
		Raster.GetPixels(img, 0, y, img.width, fmt, pix^, 0, mode);

		IF allOpaque THEN
			FOR x := 0 TO img.width - 1 DO
				row[x*3 + 1] := pix[x*4+2];
				row[x*3 + 2] := pix[x*4+1];
				row[x*3 + 3] := pix[x*4]
			END
		ELSIF hasSingleTransparentColor THEN
			FOR x := 0 TO img.width - 1 DO
				a := ORD32(pix[x*4+3]);
				IF a = 0 THEN
					row[x*3 + 1] := CHR(trnsR);
					row[x*3 + 2] := CHR(trnsG);
					row[x*3 + 3] := CHR(trnsB)
				ELSE
					row[x*3 + 1] := pix[x*4+2];
					row[x*3 + 2] := pix[x*4+1];
					row[x*3 + 3] := pix[x*4]
				END
			END
		ELSE
			FOR x := 0 TO img.width - 1 DO
				a := ORD32(pix[x*4+3]);
				IF a = 255 THEN
					row[x*4 + 1] := pix[x*4+2];
					row[x*4 + 2] := pix[x*4+1];
					row[x*4 + 3] := pix[x*4];
					row[x*4 + 4] := pix[x*4+3]
				ELSIF a = 0 THEN
					row[x*4 + 1] := 0X;
					row[x*4 + 2] := 0X;
					row[x*4 + 3] := 0X;
					row[x*4 + 4] := 0X
				ELSE
					v := (ORD32(pix[x*4+2]) * 255 + a DIV 2) DIV a;
					IF v > 255 THEN v := 255 END;
					row[x*4 + 1] := CHR(v);

					v := (ORD32(pix[x*4+1]) * 255 + a DIV 2) DIV a;
					IF v > 255 THEN v := 255 END;
					row[x*4 + 2] := CHR(v);

					v := (ORD32(pix[x*4]) * 255 + a DIV 2) DIV a;
					IF v > 255 THEN v := 255 END;
					row[x*4 + 3] := CHR(v);

					row[x*4 + 4] := pix[x*4+3]
				END
			END
		END;

		filter := ChooseFilter(row^, prior^, bpp, ls);
		SYSTEM.MOVE(ADDRESSOF(row^[0]), ADDRESSOF(filtered^[0]), SIZE(rowLen));
		ApplyFilter(filter, filtered^, prior^, bpp, ls);
		filtered[0] := CHR(filter);

		ZlibBuffers.Init(zstream.in, filtered^, 0, rowLen, rowLen);
		WHILE (zstream.res = ZlibDeflate.Ok) & (zstream.in.avail > 0) DO
			IF zstream.out.avail = 0 THEN
				FlushDeflateOutput(zstream, zbuf^, idatBuf^, idatLen, out, dcrc, u)
			END;
			ZlibDeflate.Deflate(zstream, ZlibDeflate.NoFlush)
		END;
		IF zstream.res # ZlibDeflate.Ok THEN RETURN FALSE END;

		adler := Zlib.Adler32(adler, filtered^, 0, rowLen);

		temp := prior;
		prior := row;
		row := temp
	END;

	done := FALSE;
	LOOP
		FlushDeflateOutput(zstream, zbuf^, idatBuf^, idatLen, out, dcrc, u);
		IF done THEN EXIT END;
		ZlibDeflate.Deflate(zstream, ZlibDeflate.Finish);
		IF (zstream.res # ZlibDeflate.Ok) & (zstream.res # ZlibDeflate.StreamEnd) &
		   (zstream.res # ZlibDeflate.BufError) THEN
			RETURN FALSE
		END;
		done := (zstream.out.avail # 0) OR (zstream.res = ZlibDeflate.StreamEnd)
	END;
	IF zstream.res # ZlibDeflate.StreamEnd THEN RETURN FALSE END;

	FlushDeflateOutput(zstream, zbuf^, idatBuf^, idatLen, out, dcrc, u);
	ZlibDeflate.Close(zstream);

	(* Adler32 *)
	PutBE32(b, 0, SIGNED32(adler));
	WriteIDATData(idatBuf^, idatLen, b, 0, 4, out, dcrc, u);

	CloseIDAT(idatBuf^, idatLen, out, dcrc, u);

	(* IEND *)
	crc := CRC32Bytes(-1, "IEND", 0, 4);
	PutBE32(u, 0, 0); out.Bytes(u, 0, 4);
	out.Bytes("IEND", 0, 4);
	PutBE32(u, 0, SIGNED32(SET32(crc) / SET32(-1)));
	out.Bytes(u, 0, 4);

	out.Update;
	RETURN TRUE
END WritePNG;

PROCEDURE WritePNGFile*(img : Raster.Image; f : Files.File) : BOOLEAN;
BEGIN
	IF (f = NIL) THEN RETURN FALSE END;
	RETURN WritePNG(img, f.NewWriter())
END WritePNGFile;

TYPE
	Encoder = OBJECT(Codecs.ImageEncoder)
	VAR out : Streams.Writer;
		PROCEDURE Open*(w : Streams.Writer);
		BEGIN
			out := w
		END Open;

		PROCEDURE SetQuality*(quality : SIGNED32);
		BEGIN
		END SetQuality;

		PROCEDURE WriteImage*(img : Raster.Image; VAR res : INTEGER);
		BEGIN
			IF (out # NIL) & WritePNG(img, out) THEN res := 0 ELSE res := -1 END
		END WriteImage;
	END Encoder;

PROCEDURE Factory*() : Codecs.ImageEncoder;
BEGIN
	RETURN NEW Encoder()
END Factory;

BEGIN
	InitCRC32;
END PNGEncoder.