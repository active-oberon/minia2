(* PNG 1.2 Portable Network Graphics *)
(* TF 28.9.2000 *)
(* TF 23.8.2004 updated with Codecs and Inflate *)
(* ftp://ftp.uu.net/graphics/png/images/ *)
MODULE PNGDecoder; (** AUTHOR "TF"; PURPOSE "PNG decoder"; *)

IMPORT
	SYSTEM, KernelLog, CRC, Raster, Streams, Inflate, WMGraphics, Codecs;

VAR
	StartingRow, StartingCol, RowIncrement, ColIncrement: ARRAY 7 OF SIGNED32;

TYPE
	ChunkHeader = RECORD length : SIGNED32; name : ARRAY 5 (* ....+0H*) OF CHAR END;

	PNGHead = RECORD
		width : SIGNED32;
		height : SIGNED32;
		bitDepth : SIGNED32; (* Byte *)
		colorType : SIGNED32; (* Byte *)
		compressMethod : SIGNED32; (* Byte *)
		filterMethod: SIGNED32; (* Byte *)
		interlaceMethod: SIGNED32; (* Byte *)
	END;

	PNGDecoder = OBJECT(Codecs.ImageDecoder)
	VAR
		in : Streams.Reader;
		errors : BOOLEAN;
		first, last, decoded : BOOLEAN;
		hdr : PNGHead;
		crc : CRC.CRC32Stream;
		pending : ChunkHeader; hasPending : BOOLEAN; (* header read beyond the IDAT run *)
		pendingBuf : Streams.Buffer; (* assembled zlib stream of the IDAT run *)

		pic : Raster.Image;
		format8 : Raster.Format;
		palette : Raster.Palette;

		bpp: SIGNED32; (* bytes per complete pixel rounded up to bytes*)
		pixelBytes: SIGNED32; (* target bytes per pixel: 1 = index, 3 = BGR888, 4 = BGRA8888 *)
		trnsKey : BOOLEAN; keyGray, keyR, keyG, keyB : SIGNED32; (* tRNS key color, color types 0/2 *)
		gotPLTE : BOOLEAN;

		decoder : Inflate.Reader;

		(* bytes per line - filtertyp byte *)
		PROCEDURE GetLineSize(width : SIGNED32) : SIGNED32;
		BEGIN
			CASE hdr.colorType OF
				 0: RETURN (hdr.bitDepth * width + 7) DIV 8
				|2: RETURN (hdr.bitDepth DIV 8) * 3 * width
				|3: RETURN (hdr.bitDepth * width + 7) DIV 8
				|4: RETURN (hdr.bitDepth DIV 4) * width
				|6: RETURN (hdr.bitDepth DIV 2) * width
			ELSE RETURN 0 (* unreachable: ValidHeader rejects other colour types first *)
			END
		END GetLineSize;

		PROCEDURE ValidHeader() : BOOLEAN;
			VAR ok : BOOLEAN;
		BEGIN
			ok := (hdr.width > 0) & (hdr.height > 0) & (hdr.compressMethod = 0)
				& (hdr.filterMethod = 0) & (hdr.interlaceMethod <= 1);
			IF ok THEN
				CASE hdr.colorType OF
					| 0 : ok := (hdr.bitDepth = 1) OR (hdr.bitDepth = 2) OR (hdr.bitDepth = 4) OR (hdr.bitDepth = 8) OR (hdr.bitDepth = 16)
					| 3 : ok := (hdr.bitDepth = 1) OR (hdr.bitDepth = 2) OR (hdr.bitDepth = 4) OR (hdr.bitDepth = 8)
					| 2, 4, 6 : ok := (hdr.bitDepth = 8) OR (hdr.bitDepth = 16)
				ELSE ok := FALSE
				END
			END;
			RETURN ok
		END ValidHeader;

		PROCEDURE ApplyKeyColor();
		BEGIN
			IF ~decoded & (pic # NIL) & ((hdr.colorType = 0) OR (hdr.colorType = 2)) THEN
				Raster.Create(pic, hdr.width, hdr.height, Raster.BGRA8888);
				pixelBytes := 4;
				trnsKey := TRUE
			END
		END ApplyKeyColor;

		PROCEDURE Init;
		BEGIN
			NEW(pic);
			CASE hdr.colorType OF
				0: (* grayscale possibly 1, 2, 4, 8, 16 bit *)
					(* neither 16 bit nor grayscale support in Raster *)
					Raster.Create(pic, hdr.width, hdr.height, Raster.BGR888);
					bpp := (hdr.bitDepth + 7) DIV 8;
					pixelBytes := 3
				|2: (* RGB, 8 or 16 bit*)
					(* no 16 bit support in Raster *)
					Raster.Create(pic, hdr.width, hdr.height, Raster.BGR888);
					bpp := (3 * hdr.bitDepth + 7) DIV 8;
					pixelBytes := 3
				|3: (* color mapped 1, 2, 4, 8 bit *)
					NEW(palette);
					Raster.InitPalette(palette, 256, 5);
					Raster.InitPaletteFormat(format8, palette);
					Raster.Create(pic, hdr.width, hdr.height, format8);
					bpp := 1;
					pixelBytes := 1
				|4: (* greyscale + alpha 8 or 16 bit *)
					(* neither 16 bit nor grayscale support in Raster *)
					Raster.Create(pic, hdr.width, hdr.height, Raster.BGRA8888);
					bpp := (hdr.bitDepth * 2) DIV 8;
					pixelBytes := 4
				|6: (* RGB + alpha 8 or 16 bit *)
					(* no 16 bit support in Raster *)
					Raster.Create(pic, hdr.width, hdr.height, Raster.BGRA8888);
					bpp := (4 * hdr.bitDepth) DIV 8;
					pixelBytes := 4
			ELSE Error("Unknown Color Type")
			END;
		END Init;

		PROCEDURE Decode;
		VAR pass, firstPass, lastPass, sRow, sCol, rInc, cInc : SIGNED32;
			passRows, passCols, x, y, row, col, i, cp, filter, ls : SIGNED32;
			bd, ct, kG, kR, kGn, kB, z, v : SIGNED32; key : BOOLEAN;
			len : SIZE; q : ADDRESS;
			prior, current, temp : POINTER TO ARRAY OF CHAR;
			currentByte : CHAR; bitPos : SIGNED32;
			c, r, g, b, a, dummy : CHAR;
			pixelBytes : SIGNED32;

			PROCEDURE GetNextByte() : CHAR;
			BEGIN
				currentByte := current[cp]; INC(cp);
				RETURN currentByte
			END GetNextByte;

			PROCEDURE GetNextBit() : SIGNED32;
			BEGIN
				IF bitPos MOD 8 = 0 THEN currentByte := GetNextByte(); bitPos := 0 END;
				INC(bitPos);
				RETURN ORD(LSH(currentByte, bitPos-8 )) MOD 2
			END GetNextBit;

			PROCEDURE GetNext2Bits() : SIGNED32;
			BEGIN
				IF bitPos MOD 8 = 0 THEN currentByte := GetNextByte(); bitPos := 0 END;
				INC(bitPos, 2);
				RETURN ORD(LSH(currentByte, bitPos-8)) MOD 4
			END GetNext2Bits;

			PROCEDURE GetNext4Bits() : SIGNED32;
			BEGIN
				IF bitPos MOD 8 = 0 THEN currentByte := GetNextByte(); bitPos := 0 END;
				INC(bitPos, 4);
				RETURN ORD(LSH(currentByte, bitPos-8)) MOD 16
			END GetNext4Bits;

			PROCEDURE Unfilter;
			VAR i : SIGNED32;
			BEGIN
				CASE filter OF
					| 0 :
					| 1 : FOR i := bpp TO bpp + ls - 1 DO current[i] := CHR(ORD(current[i]) + ORD(current[i-bpp])) END
					| 2 : FOR i := bpp TO bpp + ls - 1 DO current[i] := CHR(ORD(current[i]) + ORD(prior[i])) END
					| 3 : FOR i := bpp TO bpp + ls - 1 DO current[i] := CHR(ORD(current[i]) + (ORD(current[i-bpp]) + ORD(prior[i])) DIV 2) END
					| 4 : FOR i := bpp TO bpp + ls - 1 DO current[i] := CHR(ORD(current[i]) + ORD(PaethPredictor(ORD(current[i-bpp]), ORD(prior[i]), ORD(prior[i-bpp])))) END
				ELSE
					Error("illegal filter type")
				END;
			END Unfilter;

			PROCEDURE ExpandPixel(t : ADDRESS);
			BEGIN
				IF ct = 0 THEN (* grayscale *)
					CASE bd OF
						| 1 : v := GetNextBit()
						| 2 : v := GetNext2Bits()
						| 4 : v := GetNext4Bits()
						| 8 : v := ORD(GetNextByte())
						| 16 : v := ORD(GetNextByte()); dummy := GetNextByte()  (* high byte *)
					END;
					IF key & (v = kG) THEN SYSTEM.PUT32(t, 0)
					ELSE
						CASE bd OF
							| 1 : v := v * 255
							| 2 : v := v * 85
							| 4 : v := v * 17
							| 8, 16 :
						END;
						c := CHR(v);
						SYSTEM.PUT8(t, c); SYSTEM.PUT8(t + 1, c); SYSTEM.PUT8(t + 2, c);
						IF key THEN SYSTEM.PUT8(t + 3, 255) END
					END;
				ELSIF ct = 2 THEN (* rgb *)
					r := GetNextByte(); IF bd = 16 THEN dummy := GetNextByte() END;
					g := GetNextByte(); IF bd = 16 THEN dummy := GetNextByte() END;
					b := GetNextByte(); IF bd = 16 THEN dummy := GetNextByte() END;
					IF key & (ORD(r) = kR) & (ORD(g) = kGn) & (ORD(b) = kB) THEN SYSTEM.PUT32(t, 0)
					ELSE
						SYSTEM.PUT8(t, b); SYSTEM.PUT8(t + 1, g); SYSTEM.PUT8(t + 2, r);
						IF key THEN SYSTEM.PUT8(t + 3, 255) END
					END
				ELSIF ct = 3 THEN (* palette index *)
					CASE bd OF
						| 1 : v := GetNextBit()
						| 2 : v := GetNext2Bits()
						| 4 : v := GetNext4Bits()
						| 8 : v := ORD(GetNextByte())
					END;
					SYSTEM.PUT8(t, CHR(v))
				ELSIF ct = 4 THEN (* gray + alpha *)
					c := GetNextByte(); IF bd = 16 THEN dummy := GetNextByte() END;
					a := GetNextByte(); IF bd = 16 THEN dummy := GetNextByte() END;
					c := CHR((ORD32(c) * ORD32(a) + 127) DIV 255);
					SYSTEM.PUT8(t, c); SYSTEM.PUT8(t + 1, c); SYSTEM.PUT8(t + 2, c); SYSTEM.PUT8(t + 3, a)
				ELSE (* rgb + alpha *)
					r := GetNextByte(); IF bd = 16 THEN dummy := GetNextByte() END;
					g := GetNextByte(); IF bd = 16 THEN dummy := GetNextByte() END;
					b := GetNextByte(); IF bd = 16 THEN dummy := GetNextByte() END;
					a := GetNextByte(); IF bd = 16 THEN dummy := GetNextByte() END;
					IF ORD(a) = 255 THEN
						SYSTEM.PUT8(t, b); SYSTEM.PUT8(t + 1, g); SYSTEM.PUT8(t + 2, r); SYSTEM.PUT8(t + 3, a)
					ELSE
						SYSTEM.PUT8(t, CHR((ORD32(b) * ORD32(a) + 127) DIV 255));
						SYSTEM.PUT8(t + 1, CHR((ORD32(g) * ORD32(a) + 127) DIV 255));
						SYSTEM.PUT8(t + 2, CHR((ORD32(r) * ORD32(a) + 127) DIV 255));
						SYSTEM.PUT8(t + 3, a)
					END
				END
			END ExpandPixel;

		BEGIN
			IF errors OR (pic = NIL) THEN RETURN END; (* broken IHDR must never deref NIL *)
			bd := hdr.bitDepth; ct := hdr.colorType;
			key := trnsKey; kG := keyGray; kR := keyR; kGn := keyG; kB := keyB;
			pixelBytes := SELF.pixelBytes;
			ls := GetLineSize(hdr.width);
			NEW(prior, ls + bpp); NEW(current, ls + bpp);
			IF hdr.interlaceMethod = 0 THEN firstPass := 0; lastPass := 0
			ELSE firstPass := 1; lastPass := 7
			END;
			FOR pass := firstPass TO lastPass DO
				IF hdr.interlaceMethod = 0 THEN
					sRow := 0; sCol := 0; rInc := 1; cInc := 1
				ELSE
					sRow := StartingRow[pass-1]; sCol := StartingCol[pass-1];
					rInc := RowIncrement[pass-1]; cInc := ColIncrement[pass-1]
				END;
				passRows := (hdr.height - sRow + rInc - 1) DIV rInc;
				passCols := (hdr.width - sCol + cInc - 1) DIV cInc;
				IF (passRows > 0) & (passCols > 0) THEN
					ls := GetLineSize(passCols);
					FOR i := 0 TO ls + bpp - 1 DO prior[i] := 0X END;
					FOR i := 0 TO bpp - 1 DO current[i] := 0X END;
					FOR y := 0 TO passRows - 1 DO
						filter := ORD(decoder.Get());
						decoder.Bytes(current^, bpp, ls, len);
						IF len < SIZE(ls) THEN
							z := bpp + SIGNED32(len);
							FOR i := z TO bpp + ls - 1 DO current[i] := 0X END
						END;
					Unfilter;
						IF ~errors THEN
							row := sRow + y * rInc;
							q := pic.adr + row * pic.bpr;
							cp := bpp; bitPos := 0;
							FOR x := 0 TO passCols - 1 DO
								col := sCol + x * cInc;
								ExpandPixel(q + col * pixelBytes)
							END
						END;
						temp := prior; prior := current; current := temp
					END
				END
			END;
		END Decode;

		PROCEDURE ReadChunkHeader(VAR x: ChunkHeader);
		VAR i:SIGNED32;
		BEGIN
			x.length := in.Net32(); (* NOT IN CRC ! *)
			crc.Reset;
			FOR i := 0 TO 3 DO x.name[i] := GetByte() END;
			x.name[4] := CHR(0)
		END ReadChunkHeader;

		PROCEDURE Error(x : ARRAY OF CHAR);
		BEGIN
			IF ~errors THEN
				KernelLog.String("PNG Decoder : ");
				KernelLog.String(x); KernelLog.Ln;
				errors := TRUE
			END
		END Error;

		PROCEDURE SkipChunk(x : ChunkHeader);
		VAR i := SIGNED32(0);
		BEGIN
			WHILE ~errors & (i < x.length) DO
				IGNORE GetByte();
				INC(i);
			END
		END SkipChunk;

		PROCEDURE CheckCRC;
		VAR t, ccrc:SIGNED32;
		BEGIN
			ccrc := crc.GetCRC();
			t := in.Net32();
			IF ccrc # t THEN Error("crc-error"); END
		END CheckCRC;

		PROCEDURE ReadIDATData(VAR x : ChunkHeader);
		VAR tmp : POINTER TO ARRAY OF CHAR;
			i, n, blk : SIGNED32; res : INTEGER;
		BEGIN
			NEW(pendingBuf, 4096);
			NEW(tmp, 4096);
			LOOP
				n := x.length;
				IF n > 0 THEN
					WHILE n > 0 DO
						blk := n; IF blk > 4096 THEN blk := 4096 END;
						FOR i := 0 TO blk - 1 DO tmp[i] := GetByte() END;
						IF errors THEN RETURN END; (* EOF inside the data *)
						pendingBuf.Add(tmp^, 0, blk, FALSE, res);
						DEC(n, blk)
					END
				END;
				CheckCRC;
				ReadChunkHeader(x);
				IF errors THEN RETURN END; (* EOF instead of the next header *)
				IF x.name # "IDAT" THEN
					pending := x; hasPending := TRUE;
					RETURN
				END
			END;
		END ReadIDATData;

		PROCEDURE ProcessChunk(x:ChunkHeader);
		VAR i: SIGNED32;
			r, g, b : SIGNED32; dummy : CHAR; w : SIGNED32;
			data : POINTER TO ARRAY OF CHAR;
			sr : Streams.StringReader;
			len : SIZE; cmf, flg : SIGNED32;
		BEGIN
			IF x.length < 0 THEN Error("chunk length overflow"); RETURN END;
			IF first & ~(x.name = "IHDR") THEN Error("IHDR chunk expected"); SkipChunk(x); RETURN END;
			IF x.name = "IHDR" THEN
				IF ~first THEN Error("second IHDR chunk"); SkipChunk(x)
				ELSIF x.length # 13 THEN Error("IHDR length must be 13"); first := FALSE; SkipChunk(x)
				ELSE
					first := FALSE;
					hdr.width := GetLongint();
					hdr.height := GetLongint();
					hdr.bitDepth := ORD(GetByte());
					hdr.colorType := ORD(GetByte());
					hdr.compressMethod := ORD(GetByte());
					hdr.filterMethod := ORD(GetByte());
					hdr.interlaceMethod := ORD(GetByte());
					IF ~ValidHeader() THEN
						Error("invalid IHDR (dimension / method / color type + bit depth)");
					ELSE
						Init;
					END
				END
			ELSIF x.name = "PLTE" THEN
				IF decoded THEN
					Error("PLTE after IDAT"); SkipChunk(x)
				ELSIF gotPLTE THEN
					Error("multiple PLTE chunks"); SkipChunk(x)
				ELSIF x.length MOD 3 # 0 THEN
					Error("invalid PLTE length"); SkipChunk(x)
				ELSE
					IF palette = NIL THEN NEW(palette) END;
					gotPLTE := TRUE;
					i := 0;
					WHILE ~errors & (i < x.length DIV 3) DO
						dummy := GetByte(); r := ORD32(dummy);
						dummy := GetByte(); g := ORD32(dummy);
						dummy := GetByte(); b := ORD32(dummy);
						IF i < 256 THEN Raster.SetRGB(palette.col[i], r, g, b) END;
						INC(i)
					END
				END
			ELSIF x.name = "IDAT" THEN
				IF decoded THEN
					Error("IDAT chunks must be consecutive"); SkipChunk(x)
				ELSIF (pic = NIL) OR errors THEN
					SkipChunk(x)   (* defensive: a broken IHDR never reaches Decode (NIL trap) *)
				ELSIF (hdr.colorType = 3) & ~gotPLTE THEN
					Error("color type 3 without PLTE"); SkipChunk(x)
				ELSE
					ReadIDATData(x);
					IF ~errors THEN
						len := pendingBuf.GetLength();
						IF len < 2 THEN
							Error("truncated zlib stream")
						ELSE
							data := pendingBuf.GetString();
							NEW(sr, len); sr.SetRaw(data^, 0, len);   (* exact length - NOT Buffer.GetReader (capacity!) *)
							cmf := ORD(sr.Get()); flg := ORD(sr.Get());
							IF (cmf DIV 16 > 7) OR (cmf MOD 16 # 8) OR ((ASH(cmf, 8) + flg) MOD 31 # 0) OR (ASH(flg, -5) MOD 2 # 0) THEN
								Error("invalid zlib header")   (* CM must be deflate, window <= 32K, FCHECK, no preset dictionary *)
							ELSE
								NEW(decoder, sr);
								Decode;
								decoded := TRUE
							END
						END
					END;
					RETURN   (* this branch consumed its own data and CRCs *)
				END
			ELSIF x.name = "gAMA" THEN SkipChunk(x)
			ELSIF x.name = "sBIT" THEN SkipChunk(x)
			ELSIF x.name = "cHRM" THEN SkipChunk(x)
			ELSIF x.name = "tRNS" THEN
				IF hdr.colorType = 3 THEN
					IF palette # NIL THEN
						i := 0;
						WHILE ~errors & (i < x.length) DO
							dummy := GetByte();
							IF i < 256 THEN
								palette.col[i][3] := dummy;
								palette.col[i][0] := CHR((ORD32(palette.col[i][0]) * ORD32(dummy) + 127) DIV 255);
								palette.col[i][1] := CHR((ORD32(palette.col[i][1]) * ORD32(dummy) + 127) DIV 255);
								palette.col[i][2] := CHR((ORD32(palette.col[i][2]) * ORD32(dummy) + 127) DIV 255)
							END;
							INC(i)
						END
					ELSE
						Error("tRNS without PLTE"); SkipChunk(x)
					END
				ELSIF ~decoded & (hdr.colorType = 0) & (x.length = 2) THEN
					w := ASH(ORD(GetByte()), 8) + ORD(GetByte());
					IF hdr.bitDepth = 16 THEN keyGray := ASH(w, -8) ELSE keyGray := w END;
					ApplyKeyColor()
				ELSIF ~decoded & (hdr.colorType = 2) & (x.length = 6) THEN
					w := ASH(ORD(GetByte()), 8) + ORD(GetByte());
					IF hdr.bitDepth = 16 THEN keyR := ASH(w, -8) ELSE keyR := w END;
					w := ASH(ORD(GetByte()), 8) + ORD(GetByte());
					IF hdr.bitDepth = 16 THEN keyG := ASH(w, -8) ELSE keyG := w END;
					w := ASH(ORD(GetByte()), 8) + ORD(GetByte());
					IF hdr.bitDepth = 16 THEN keyB := ASH(w, -8) ELSE keyB := w END;
					ApplyKeyColor()
				ELSE SkipChunk(x)   (* key chunk of wrong length / colour type / after IDAT: ignore *)
				END
			ELSIF x.name = "bKGD" THEN SkipChunk(x)
			ELSIF x.name = "hIST" THEN SkipChunk(x)
			ELSIF x.name = "tEXt" THEN SkipChunk(x)
			ELSIF x.name = "zTXt" THEN SkipChunk(x)
			ELSIF x.name = "pHYs" THEN SkipChunk(x)
			ELSIF x.name = "oFFs" THEN SkipChunk(x)
			ELSIF x.name = "tIME" THEN SkipChunk(x)
			ELSIF x.name = "IEND" THEN
				IF x.length # 0 THEN TRACE("IEND length must be 0") END;
				last := TRUE; SkipChunk(x)
			ELSE
				IF (x.name[0] >= "A") & (x.name[0] <= "Z") THEN Error("unknown critical chunk")	END;
				SkipChunk(x)
			END;
			CheckCRC   (* every chunk reaching the tail: the IDAT branch verifies its own CRCs and RETURNs early *)
		END ProcessChunk;

		PROCEDURE GetByte(): CHAR;
		VAR result : CHAR;
		BEGIN
			in.Char(result);
			IF in.res # Streams.Ok THEN Error("unexpected end of stream")   (* Char returns 0X at EOF *)
			ELSE crc.Char(result)
			END;
			RETURN result
		END GetByte;

		PROCEDURE GetLongint():SIGNED32;
		VAR result:SIGNED32;
		BEGIN
			result := ASH(ORD(GetByte()), 24);
			INC(result, ASH(ORD(GetByte()), 16));
			INC(result, ASH(ORD(GetByte()), 8));
			INC(result, ORD(GetByte()));
			RETURN result
		END GetLongint;

		PROCEDURE Open*(in : Streams.Reader; VAR res : INTEGER);
		VAR ch : ChunkHeader;
			i : SIGNED32;
			isPNG : BOOLEAN;
			m : CHAR;
		BEGIN
			res := -1;
			IF in = NIL THEN Error("Input Stream is NIL"); RETURN END;
			NEW(crc);
			SELF.in := in;

			errors := FALSE; first := TRUE; last := FALSE; decoded := FALSE; hasPending := FALSE;
			pic := NIL; palette := NIL; decoder := NIL; pendingBuf := NIL;
			pending.name[0] := CHR(0); pending.length := 0;
			pixelBytes := 0; trnsKey := FALSE; gotPLTE := FALSE;
			keyGray := -1; keyR := -1; keyG := -1; keyB := -1;
			isPNG := TRUE;
			FOR i := 0 TO 7 DO
				in.Char(m);   (* the signature is not part of any chunk CRC *)
				IF m # MagicID[i] THEN isPNG := FALSE END
			END;
			IF ~isPNG THEN Error("Not a PNG stream")
			ELSE
				ReadChunkHeader(ch);
				IF ~errors THEN ProcessChunk(ch) END;
				IF ~errors THEN res := 0 END
			END
		END Open;

		PROCEDURE GetImageInfo*(VAR width, height : SIZE; VAR format, maxProgressionLevel : SIGNED32);
		BEGIN
			width := hdr.width;
			height := hdr.height;
			format := 0;
			maxProgressionLevel := 0
		END GetImageInfo;

		PROCEDURE GetNativeImage*(VAR img : Raster.Image);
		VAR ch : ChunkHeader;
		BEGIN
			IF errors THEN img := NIL
			ELSIF last THEN
				IF ~decoded THEN
					Error("no IDAT chunk"); img := NIL
				ELSE
					img := pic
				END;
			ELSE
				REPEAT
					IF hasPending THEN ch := pending; hasPending := FALSE
					ELSE ReadChunkHeader(ch)
					END;
					IF ~errors THEN ProcessChunk(ch) END
				UNTIL last OR errors;
				IF ~errors THEN
					IF ~decoded THEN Error("no IDAT chunk"); img := NIL
					ELSE img := pic
					END
				ELSE img := NIL
				END
			END
		END GetNativeImage;

		PROCEDURE Render*(img : Raster.Image);
		VAR canvas : WMGraphics.BufferCanvas; p := pic;
		BEGIN
			IF ~decoded & ~last & ~errors THEN GetNativeImage(p) END;
			IF ~decoded THEN p := NIL END;
			IF (p # NIL) & (img # NIL) THEN
			NEW(canvas, img);
			canvas.DrawImage(0, 0, p, WMGraphics.ModeCopy)
			END
		END Render;

	END PNGDecoder;

VAR MagicID : ARRAY 8 OF CHAR;

	PROCEDURE PaethPredictor(a, b, c : SIGNED32) : CHAR;
	VAR pa, pb, pc:SIGNED32;
	BEGIN
		(*
		p := a + b - c; pa := ABS(p - a); pb := ABS(p - b); pc := ABS(p - c);
		*)
		pa := ABS(b-c); pb := ABS(a-c); pc := ABS(a+b-2*c);
		IF (pa <= pb) & (pa <= pc) THEN RETURN CHR(a)
		ELSIF (pb <= pc) THEN RETURN CHR(b)
		ELSE RETURN CHR(c)
		END
	END PaethPredictor;

PROCEDURE Factory*():  Codecs.ImageDecoder;
VAR p : PNGDecoder;
BEGIN
	NEW(p);
	RETURN p
END Factory;

BEGIN
	MagicID[0]:=CHR(137); MagicID[1]:='P'; MagicID[2]:='N'; MagicID[3]:='G'; MagicID[4]:=CHR(13);
	MagicID[5]:=CHR(10); MagicID[6]:=CHR(26); MagicID[7]:=CHR(10);

	(* constants for incremental decoding *)
	StartingRow[0]:=0; StartingRow[1]:=0; StartingRow[2]:=4; StartingRow[3]:=0;
	StartingRow[4]:=2; StartingRow[5]:=0;StartingRow[6]:=1;

	StartingCol[0]:=0; StartingCol[1]:=4; StartingCol[2]:=0; StartingCol[3]:=2;
	StartingCol[4]:=0; StartingCol[5]:=1;StartingCol[6]:=0;

	RowIncrement[0]:=8; RowIncrement[1]:=8; RowIncrement[2]:=8; RowIncrement[3]:=4;
	RowIncrement[4]:=4; RowIncrement[5]:=2; RowIncrement[6]:=2;

	ColIncrement[0]:=8; ColIncrement[1]:=8; ColIncrement[2]:=4; ColIncrement[3]:=4;
	ColIncrement[4]:=2; ColIncrement[5]:=2; ColIncrement[6]:=1
END PNGDecoder.

System.Free PNGDecoder ~
y.png ~
