* Emite una factura y guarda el PDF. Necesita una clave en FACTUREAR_API_KEY (con test_sk_ es de prueba).
LOCAL loApi, loDatos, loFactura, loCae, loEx, loError
SET PROCEDURE TO facturear ADDITIVE

loDatos = CREATEOBJECT("FacturearInvoice")
loDatos.impTotal = 15000
loDatos.description = "Clase de guitarra"

TRY
	loApi = CREATEOBJECT("Facturear")
	loFactura = loApi.Invoices.CreateAndWait(loDatos)
	loCae = FacturearCaeOf(loFactura)
	? "Factura", loFactura.voucherNumber, "CAE", loCae.cae, "vence", loCae.expiresAt
	STRTOFILE(loApi.Invoices.Pdf(loFactura.id), "factura.pdf")
CATCH TO loEx WHEN VARTYPE(loEx.UserValue) == "O"
	loError = loEx.UserValue
	? loError.Kind, loError.Message
	? "Clave para reintentar:", loError.IdempotencyKey
ENDTRY
