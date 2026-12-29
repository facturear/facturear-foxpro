* Factura todo un cursor en un lote. Las columnas se llaman como los campos de la API.
LOCAL loApi, loFacturas, loFila, loLote, loItem, lnItem, loMotivos
SET PROCEDURE TO facturear ADDITIVE

CREATE CURSOR pendientes (impTotal N(12,2), docTipo I, docNro N(11), clientName C(40) NULL, description C(60))
INSERT INTO pendientes VALUES (12100.50, 96, 30111222, "Juan Perez", "Pedido 1041")
INSERT INTO pendientes VALUES (8400, 99, 0, .NULL., "Pedido 1042")

loFacturas = CREATEOBJECT("Collection")
SCAN
	SCATTER NAME loFila
	loFacturas.Add(loFila)
ENDSCAN

loApi = CREATEOBJECT("Facturear")
loLote = loApi.Invoices.CreateBatch(loFacturas, "pedidos-2027-01-04")
loLote = loApi.Batches.Wait(loLote.batchId)
FOR lnItem = 1 TO loLote.items.Count
	loItem = loLote.items.Item(lnItem)
	IF loItem.status == "completed"
		? loItem.requestBody.description, loItem.responseBody.invoiceId
	ELSE
		loMotivos = FacturearErrorMessagesOf(loItem)
		? loItem.requestBody.description, loMotivos.Item(1)
	ENDIF
ENDFOR
