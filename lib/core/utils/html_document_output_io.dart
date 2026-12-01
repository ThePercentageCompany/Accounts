import 'dart:io';

import 'package:tpc_invoice/core/utils/html_document_output.dart';
import 'package:url_launcher/url_launcher.dart';

// Windows opens the design in the default browser, which prints it and saves
// it as PDF with full HTML/CSS support. Mobile needs a native HTML-to-PDF
// renderer (for example the `printing` package) before it can join in.
final htmlDocumentOutputSupportedPlatform = Platform.isWindows;

Future<HtmlDocumentOutput> openHtmlDocumentPlatform(
    String html, String title) async {
  if (!Platform.isWindows) {
    throw UnsupportedError('HTML document designs open on web and Windows.');
  }
  final safe = title.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_');
  final dir = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}'
      'tpc_documents');
  await dir.create(recursive: true);
  final file = File('${dir.path}${Platform.pathSeparator}'
      '${safe.isEmpty ? 'document' : safe}.html');
  await file.writeAsString(html, flush: true);
  if (!await launchUrl(Uri.file(file.path))) {
    throw StateError('Could not open the document in your browser.');
  }
  return HtmlDocumentOutput.openedInBrowser;
}
