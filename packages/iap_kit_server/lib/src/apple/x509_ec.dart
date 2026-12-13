import 'dart:convert';
import 'dart:typed_data';

import 'package:asn1lib/asn1lib.dart';
import 'package:pointycastle/api.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/digests/sha384.dart';
import 'package:pointycastle/ecc/api.dart';
import 'package:pointycastle/ecc/curves/secp256r1.dart';
import 'package:pointycastle/ecc/curves/secp384r1.dart';
import 'package:pointycastle/macs/hmac.dart';
import 'package:pointycastle/signers/ecdsa_signer.dart';

/// OIDs relevant to App Store X.509 certificates and ECDSA keys.
abstract final class AppleX509Oids {
  static const ecPublicKey = '1.2.840.10045.2.1';
  static const prime256v1 = '1.2.840.10045.3.1.7';
  static const secp384r1 = '1.3.132.0.34';
  static const ecdsaWithSha256 = '1.2.840.10045.4.3.2';
  static const ecdsaWithSha384 = '1.2.840.10045.4.3.3';
  static const basicConstraints = '2.5.29.19';

  /// Apple Worldwide Developer Relations (WWDR) intermediate marker OID.
  static const appleWwdrIntermediate = '1.2.840.113635.100.6.2.1';

  /// Apple App Store / receipt signing leaf extension OID.
  static const appleAppStoreReceiptLeaf = '1.2.840.113635.100.6.11.1';
}

/// Parsed X.509 certificate with the raw TBS bytes and EC public key needed
/// for chain verification.
class ParsedX509Certificate {
  ParsedX509Certificate({
    required this.derBytes,
    required this.tbsBytes,
    required this.signatureAlgorithmOid,
    required this.signatureR,
    required this.signatureS,
    required this.notBefore,
    required this.notAfter,
    required this.ecPublicKey,
    required this.curveOid,
    required this.extensionOids,
    required this.isCa,
  });

  final Uint8List derBytes;
  final Uint8List tbsBytes;
  final String signatureAlgorithmOid;
  final BigInt signatureR;
  final BigInt signatureS;
  final DateTime notBefore;
  final DateTime notAfter;
  final ECPublicKey ecPublicKey;
  final String curveOid;
  final Set<String> extensionOids;
  final bool isCa;

  bool hasExtension(String oid) => extensionOids.contains(oid);

  bool isValidAt(DateTime instant) =>
      !instant.isBefore(notBefore) && !instant.isAfter(notAfter);

  factory ParsedX509Certificate.fromDer(Uint8List derBytes) {
    final top = ASN1Parser(derBytes, relaxedParsing: true).nextObject();
    if (top is! ASN1Sequence || top.elements.length < 3) {
      throw const FormatException('X.509 certificate must be a 3-element SEQUENCE');
    }
    final tbsObj = top.elements[0];
    if (tbsObj is! ASN1Sequence) {
      throw const FormatException('Invalid TBSCertificate');
    }
    final tbsBytes = tbsObj.encodedBytes;

    // SignatureAlgorithm AlgorithmIdentifier ::= SEQUENCE { algorithm, ... }
    final sigAlgSeq = top.elements[1];
    if (sigAlgSeq is! ASN1Sequence || sigAlgSeq.elements.isEmpty) {
      throw const FormatException('Invalid signatureAlgorithm');
    }
    final sigAlgOidObj = sigAlgSeq.elements[0];
    if (sigAlgOidObj is! ASN1ObjectIdentifier || sigAlgOidObj.identifier == null) {
      throw const FormatException('Invalid signatureAlgorithm OID');
    }
    final signatureAlgorithmOid = sigAlgOidObj.identifier!;

    // signatureValue BIT STRING containing DER SEQUENCE { r INTEGER, s INTEGER }
    final sigBitStr = top.elements[2];
    if (sigBitStr is! ASN1BitString) {
      throw const FormatException('Invalid signatureValue BIT STRING');
    }
    final sigSeq = ASN1Parser(
      Uint8List.fromList(sigBitStr.stringValue),
      relaxedParsing: true,
    ).nextObject();
    if (sigSeq is! ASN1Sequence || sigSeq.elements.length < 2) {
      throw const FormatException('Invalid ECDSA signature SEQUENCE');
    }
    final rObj = sigSeq.elements[0];
    final sObj = sigSeq.elements[1];
    if (rObj is! ASN1Integer || sObj is! ASN1Integer) {
      throw const FormatException('Invalid ECDSA r/s integers');
    }

    // Parse TBSCertificate fields.
    final tbs = tbsObj.elements;
    var idx = 0;
    if (tbs.isNotEmpty && tbs[0].tag == 0xA0) {
      // Optional [0] EXPLICIT Version
      idx = 1;
    }
    // serialNumber(idx), signature(idx+1), issuer(idx+2), validity(idx+3),
    // subject(idx+4), subjectPublicKeyInfo(idx+5)
    if (tbs.length <= idx + 5) {
      throw const FormatException('Truncated TBSCertificate');
    }

    final validityObj = tbs[idx + 3];
    if (validityObj is! ASN1Sequence || validityObj.elements.length < 2) {
      throw const FormatException('Invalid X.509 validity');
    }
    final notBefore = _parseAsn1Time(validityObj.elements[0]);
    final notAfter = _parseAsn1Time(validityObj.elements[1]);

    final spkiObj = tbs[idx + 5];
    final (ecPublicKey, curveOid) = _parseSubjectPublicKeyInfo(spkiObj);

    final extensionOids = <String>{};
    var isCa = false;
    for (var i = idx + 6; i < tbs.length; i++) {
      final field = tbs[i];
      if (field.tag == 0xA3) {
        // [3] EXPLICIT Extensions ::= SEQUENCE OF Extension
        final extSeq = ASN1Parser(
          field.valueBytes(),
          relaxedParsing: true,
        ).nextObject();
        if (extSeq is ASN1Sequence) {
          for (final ext in extSeq.elements) {
            if (ext is! ASN1Sequence || ext.elements.isEmpty) continue;
            final oidObj = ext.elements[0];
            if (oidObj is! ASN1ObjectIdentifier || oidObj.identifier == null) {
              continue;
            }
            final oid = oidObj.identifier!;
            extensionOids.add(oid);
            if (oid == AppleX509Oids.basicConstraints) {
              final oct = ext.elements.last;
              if (oct is ASN1OctetString) {
                final bc = ASN1Parser(
                  oct.valueBytes(),
                  relaxedParsing: true,
                ).nextObject();
                if (bc is ASN1Sequence &&
                    bc.elements.isNotEmpty &&
                    bc.elements[0] is ASN1Boolean) {
                  isCa = (bc.elements[0] as ASN1Boolean).booleanValue;
                }
              }
            }
          }
        }
      }
    }

    return ParsedX509Certificate(
      derBytes: derBytes,
      tbsBytes: tbsBytes,
      signatureAlgorithmOid: signatureAlgorithmOid,
      signatureR: rObj.valueAsBigInteger,
      signatureS: sObj.valueAsBigInteger,
      notBefore: notBefore,
      notAfter: notAfter,
      ecPublicKey: ecPublicKey,
      curveOid: curveOid,
      extensionOids: Set.unmodifiable(extensionOids),
      isCa: isCa,
    );
  }
}

DateTime _parseAsn1Time(ASN1Object obj) {
  if (obj is ASN1UtcTime) return obj.dateTimeValue.toUtc();
  if (obj is ASN1GeneralizedTime) return obj.dateTimeValue.toUtc();
  throw FormatException('Unsupported ASN.1 time type ${obj.runtimeType}');
}

(ECPublicKey, String) _parseSubjectPublicKeyInfo(ASN1Object obj) {
  if (obj is! ASN1Sequence || obj.elements.length < 2) {
    throw const FormatException('Invalid SubjectPublicKeyInfo');
  }
  final alg = obj.elements[0];
  if (alg is! ASN1Sequence || alg.elements.length < 2) {
    throw const FormatException('Invalid SubjectPublicKeyInfo AlgorithmIdentifier');
  }
  final algOid = alg.elements[0];
  final curveOidObj = alg.elements[1];
  if (algOid is! ASN1ObjectIdentifier ||
      algOid.identifier != AppleX509Oids.ecPublicKey) {
    throw const FormatException('Only EC public keys are supported');
  }
  if (curveOidObj is! ASN1ObjectIdentifier || curveOidObj.identifier == null) {
    throw const FormatException('Missing EC curve OID');
  }
  final curveOid = curveOidObj.identifier!;
  final params = _domainForCurveOid(curveOid);

  final bitStr = obj.elements[1];
  if (bitStr is! ASN1BitString) {
    throw const FormatException('Invalid subjectPublicKey BIT STRING');
  }
  final pointBytes = Uint8List.fromList(bitStr.stringValue);
  final point = params.curve.decodePoint(pointBytes);
  if (point == null) {
    throw const FormatException('Invalid EC public key point');
  }
  return (ECPublicKey(point, params), curveOid);
}

ECDomainParameters _domainForCurveOid(String oid) => switch (oid) {
  AppleX509Oids.prime256v1 => ECCurve_secp256r1(),
  AppleX509Oids.secp384r1 => ECCurve_secp384r1(),
  _ => throw FormatException('Unsupported EC curve OID $oid'),
};

Digest _digestForSigOid(String oid) => switch (oid) {
  AppleX509Oids.ecdsaWithSha256 => SHA256Digest(),
  AppleX509Oids.ecdsaWithSha384 => SHA384Digest(),
  _ => throw FormatException('Unsupported signature algorithm OID $oid'),
};

/// Verifies that [child]'s X.509 signature was created by [issuer]'s key.
bool verifyCertificateSignature(
  ParsedX509Certificate child,
  ParsedX509Certificate issuer,
) {
  try {
    final digest = _digestForSigOid(child.signatureAlgorithmOid);
    final signer = ECDSASigner(digest, null)
      ..init(false, PublicKeyParameter<ECPublicKey>(issuer.ecPublicKey));
    return signer.verifySignature(
      child.tbsBytes,
      ECSignature(child.signatureR, child.signatureS),
    );
  } catch (_) {
    return false;
  }
}

/// Verifies an ES256 JWS signature (`r || s`, 64 bytes) against [leafKey].
bool verifyEs256JwsSignature(
  Uint8List signingInputBytes,
  Uint8List rawSig64,
  ECPublicKey leafKey,
) {
  if (rawSig64.length != 64) return false;
  final r = _bytesToBigInt(rawSig64.sublist(0, 32));
  final s = _bytesToBigInt(rawSig64.sublist(32, 64));
  if (r <= BigInt.zero || s <= BigInt.zero) return false;
  try {
    final signer = ECDSASigner(SHA256Digest(), null)
      ..init(false, PublicKeyParameter<ECPublicKey>(leafKey));
    return signer.verifySignature(signingInputBytes, ECSignature(r, s));
  } catch (_) {
    return false;
  }
}

/// Parses a `.p8` (PKCS#8) or SEC1 (`EC PRIVATE KEY`) PEM private key for P-256.
ECPrivateKey parseEcPrivateKeyPem(String pem) {
  final stripped = pem
      .replaceAll(RegExp(r'-----BEGIN [^-]+-----'), '')
      .replaceAll(RegExp(r'-----END [^-]+-----'), '')
      .replaceAll(RegExp(r'\s+'), '');
  final der = base64Decode(stripped);
  final top = ASN1Parser(Uint8List.fromList(der), relaxedParsing: true)
      .nextObject();
  if (top is! ASN1Sequence || top.elements.length < 2) {
    throw const FormatException('Invalid EC private key PEM');
  }

  Uint8List? ecKeyBytes;
  // PKCS#8: SEQUENCE { version INTEGER, alg SEQUENCE, privateKey OCTET STRING }
  if (top.elements.length >= 3 &&
      top.elements[1] is ASN1Sequence &&
      top.elements[2] is ASN1OctetString) {
    ecKeyBytes = (top.elements[2] as ASN1OctetString).valueBytes();
  }

  final ecSeq = ecKeyBytes == null
      ? top
      : ASN1Parser(ecKeyBytes, relaxedParsing: true).nextObject();
  if (ecSeq is! ASN1Sequence ||
      ecSeq.elements.length < 2 ||
      ecSeq.elements[1] is! ASN1OctetString) {
    throw const FormatException('Invalid inner ECPrivateKey structure');
  }
  final dBytes = (ecSeq.elements[1] as ASN1OctetString).valueBytes();
  final d = _bytesToBigInt(dBytes);
  return ECPrivateKey(d, ECCurve_secp256r1());
}

/// Parses a SubjectPublicKeyInfo PEM (`BEGIN PUBLIC KEY`) for EC P-256 / P-384.
ECPublicKey parseEcPublicKeyPem(String pem) {
  final stripped = pem
      .replaceAll(RegExp(r'-----BEGIN [^-]+-----'), '')
      .replaceAll(RegExp(r'-----END [^-]+-----'), '')
      .replaceAll(RegExp(r'\s+'), '');
  final der = Uint8List.fromList(base64Decode(stripped));
  final spki = ASN1Parser(der, relaxedParsing: true).nextObject();
  return _parseSubjectPublicKeyInfo(spki).$1;
}

/// Signs [signingInputBytes] with deterministic ES256 (RFC 6979) and returns
/// the 64-byte raw `r || s` JWS signature.
Uint8List signEs256(Uint8List signingInputBytes, ECPrivateKey privateKey) {
  final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
    ..init(true, PrivateKeyParameter<ECPrivateKey>(privateKey));
  final sig = signer.generateSignature(signingInputBytes) as ECSignature;
  final out = Uint8List(64);
  _writeBigIntFixed(sig.r, out, 0, 32);
  _writeBigIntFixed(sig.s, out, 32, 32);
  return out;
}

BigInt _bytesToBigInt(List<int> bytes) {
  var result = BigInt.zero;
  for (final b in bytes) {
    result = (result << 8) | BigInt.from(b & 0xff);
  }
  return result;
}

void _writeBigIntFixed(BigInt value, Uint8List out, int offset, int length) {
  var v = value;
  for (var i = offset + length - 1; i >= offset; i--) {
    out[i] = (v & BigInt.from(0xff)).toInt();
    v >>= 8;
  }
}

/// Decodes JWS base64url (handles missing `=` padding).
Uint8List decodeBase64Url(String input) =>
    Uint8List.fromList(base64Url.decode(base64Url.normalize(input)));

/// Encodes bytes as unpadded base64url (RFC 7515).
String encodeBase64Url(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');
