import 'package:tpc_invoice/core/utils/html_document_output.dart';
import 'package:tpc_invoice/core/utils/report_print.dart';

const htmlDocumentOutputSupportedPlatform = true;

Future<HtmlDocumentOutput> openHtmlDocumentPlatform(
    String html, String title) async {
  await printReport(html);
  return HtmlDocumentOutput.printDialog;
}
