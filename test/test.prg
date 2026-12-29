* Corre contra test/mock_server.py (puerto 8765) y test/scripted_server.py (puerto 8766).
* DO test WITH "C:\ruta\del\repo": escribe el resultado en test\test.log
LPARAMETERS tcRoot
#INCLUDE ..\src\facturear.h
#DEFINE MOCK "http://127.0.0.1:8765"
#DEFINE SCRIPTED "http://127.0.0.1:8766"
PRIVATE pcRoot, pcLog, pnFailed, pcTest, poApi, pnScript
LOCAL laTests[1], lnIndex, loEx, lnStart
pcRoot = ADDBS(tcRoot)
pcLog = pcRoot + "test\test.log"
pnFailed = 0
pnScript = 0
STRTOFILE("", pcLog)
SET TALK OFF
SET SAFETY OFF
SET EXACT OFF
SET PROCEDURE TO (pcRoot + "src\facturear.prg")
Write(VERSION())

FOR lnIndex = 1 TO ALINES(laTests, FILETOSTR(pcRoot + "test\test.prg"))
	IF LEFT(laTests[lnIndex], 12) == "PROCEDURE T_"
		pcTest = SUBSTR(laTests[lnIndex], 11)
		lnStart = SECONDS()
		TRY
			poApi = CREATEOBJECT("Facturear", "test_sk_mock", MOCK)
			DO (pcTest)
			Write("ok    " + pcTest + " (" + LTRIM(STR(SECONDS() - lnStart, 10, 1)) + " s)")
		CATCH TO loEx
			pnFailed = pnFailed + 1
			Write("FALLO " + pcTest + ": " + Reason(loEx))
		ENDTRY
	ENDIF
ENDFOR
Write(IIF(pnFailed = 0, "TODO BIEN", "FALLARON " + LTRIM(STR(pnFailed))))
RETURN pnFailed

PROCEDURE T_emite_y_espera_el_cae
	LOCAL loFactura, loCae
	loFactura = poApi.Invoices.CreateAndWait(Factura(15000, "Clase de guitarra"), .F., 10, 0.01)
	Same(loFactura.status, "success")
	loCae = FacturearCaeOf(loFactura)
	Same(loCae.cae, "75123456789012")
	Same(loCae.expiresAt, "20270110")
	Same(Of(poApi.Invoices.Get(loFactura.id), "voucherNumber"), loFactura.voucherNumber)
	Same(ISNULL(FacturearCaeOf(Parse('{"feCabResp":null}'))), .T.)
ENDPROC

PROCEDURE T_la_misma_clave_no_duplica
	LOCAL lcKey, loFirst, loSecond, loError
	lcKey = FacturearUuid()
	loFirst = poApi.Invoices.Create(Factura(100), lcKey)
	loSecond = poApi.Invoices.Create(Factura(100), lcKey + "   ")
	Same(loSecond.batchId, loFirst.batchId)
	Same(loFirst.replayed, .F.)
	Same(loSecond.replayed, .T.)
	Same(loSecond.idempotencyKey, lcKey)
	PRIVATE pcKey
	pcKey = lcKey
	loError = Fails("poApi.Invoices.Create(Factura(200), pcKey)", "ApiError")
	Same(loError.Status, 422)
	Same(loError.Code, "IDEMPOTENCY_KEY_REUSED")
	Same(loError.IdempotencyKey, lcKey)
ENDPROC

PROCEDURE T_reintenta_503_429_y_cortes
	Same(Of(poApi.Invoices.Create(Factura(1, "flaky")), "replayed"), .F.)
	Same(Of(poApi.Invoices.Create(Factura(1, "rate")), "replayed"), .F.)
	* La primera vez se encolo y se corto la conexion: el reintento recibe esa misma respuesta
	Same(Of(poApi.Invoices.Create(Factura(1, "drop")), "replayed"), .T.)
ENDPROC

PROCEDURE T_sin_reintentos_un_corte_avisa_con_la_clave
	LOCAL loError
	poApi.MaxRetries = 0
	loError = Fails("poApi.Invoices.Create(Factura(1, 'drop'), 'pedido-1')", "ConnectionError")
	Same(loError.IdempotencyKey, "pedido-1")
	Same(EMPTY(loError.Cause), .F.)
	Same("test_sk" $ loError.Cause + loError.Message, .F.)
	poApi.BaseUrl = "http://127.0.0.1:1"
	Fails("poApi.Invoices.List()", "ConnectionError")
ENDPROC

PROCEDURE T_si_se_acaba_el_tiempo_es_un_corte
	LOCAL loError
	Script('[{"delay":4,"body":"{}"}]', 0)
	poApi.TimeoutSeconds = 1
	loError = Fails("poApi.Invoices.Create(Factura(1), 'pedido-2')", "ConnectionError")
	Same(loError.IdempotencyKey, "pedido-2")
ENDPROC

PROCEDURE T_un_rechazo_trae_el_motivo
	LOCAL loError
	loError = Fails("poApi.Invoices.CreateAndWait(Factura(1, 'reject'), 'pedido-8', 10, 0.01)", "InvoiceRejectedError")
	Same(LEFT(loError.Messages.Item(1), 5), "10016")
	Same(loError.Message, loError.Messages.Item(1))
	Same(loError.IdempotencyKey, "pedido-8")
	Same(LEFT(loError.BatchId, 4), "bat_")
	Same(loError.Item.status, "error")
ENDPROC

PROCEDURE T_si_el_lote_no_termina_avisa_cual_es
	LOCAL loError
	loError = Fails("poApi.Invoices.CreateAndWait(Factura(1, 'stuck'), 'pedido-9', 0.05, 0.01)", "BatchTimeoutError")
	Same(LEFT(loError.BatchId, 4), "bat_")
	Same(loError.IdempotencyKey, "pedido-9")
	Same("no emitas la factura de nuevo" $ loError.Message, .T.)
ENDPROC

PROCEDURE T_los_errores_traen_codigo_y_que_hacer
	LOCAL loError
	loError = Fails("poApi.Invoices.Create(Factura(1, 'plan'))", "ApiError")
	Same(loError.Status, 403)
	Same(loError.Code, "PLAN_REQUIRED")
	Same(loError.Body.upgradeUrl, "https://www.facture.ar/app/planes")
	Same(EMPTY(loError.Resolution), .F.)
	loError = Fails("poApi.Invoices.Create(Factura(0))", "ApiError")
	Same(loError.Status, 400)
	Same(loError.Body.details.Count, 1)
	poApi = CREATEOBJECT("Facturear", "mala", MOCK)
	loError = Fails("poApi.Invoices.List()", "ApiError")
	Same(loError.Status, 401)
	Same(loError.Code, "unauthorized")
ENDPROC

PROCEDURE T_lotes
	LOCAL loFacturas, loMas, loQueued, loBatch, loFailed, lnIndex
	loFacturas = CREATEOBJECT("Collection")
	loFacturas.Add(Factura(10))
	loFacturas.Add(Factura(20, "reject"))
	loQueued = poApi.Invoices.CreateBatch(loFacturas)
	loMas = CREATEOBJECT("Collection")
	loMas.Add(Factura(30))
	poApi.Batches.Add(loQueued.batchId, loMas)
	loBatch = poApi.Batches.Wait(loQueued.batchId, 10, 0.01)
	Same(loBatch.status, "completed_with_errors")
	Same(loBatch.successfulItems, 2)
	Same(loBatch.failedItems, 1)
	FOR lnIndex = 1 TO loBatch.items.Count
		IF loBatch.items.Item(lnIndex).status == "error"
			loFailed = loBatch.items.Item(lnIndex)
		ENDIF
	ENDFOR
	Same(Of(poApi.Batches.RetryItem(loBatch.id, loFailed.id), "newStatus"), "pending")
	Same(Of(poApi.Batches.Wait(loBatch.id, 10, 0.01), "status"), "completed")
	Same(Of(poApi.Batches.List(CREATEOBJECT("FacturearObject", "limit", 1)), "batches.Count"), 1)
	Fails("poApi.Invoices.CreateBatch(Factura(1))", "FacturearError")
	Fails("poApi.Invoices.Create(CREATEOBJECT('Collection'))", "FacturearError")
	Fails("poApi.Batches.Get('  ')", "FacturearError")
ENDPROC

PROCEDURE T_listar_pdf_xml_mail_y_anular
	LOCAL loDatos, loFactura, loPagina, lcNandu, loError, loMails
	PRIVATE pcId
	lcNandu = CHR(209) + "and" + CHR(250)
	loDatos = Factura(500)
	loDatos.clientName = "Ana " + lcNandu
	loFactura = poApi.Invoices.CreateAndWait(loDatos, .F., 10, 0.01)
	Same(loFactura.feCAEReq.clientName, "Ana " + lcNandu)
	loPagina = poApi.Invoices.List(CREATEOBJECT("FacturearObject", "receptor", lcNandu, "limit", 5, "status", "success", "page", .NULL.))
	Same(loPagina.invoices.Item(1).id, loFactura.id)
	Same(loPagina.pagination.limit, 5)
	Same(loPagina.pagination.hasPrevPage, .F.)
	Same(LEFT(poApi.Invoices.Pdf(loFactura.id), 5), "%PDF-")
	Same("FECAESolicitarResponse" $ poApi.Invoices.Xml(loFactura.id), .T.)
	loMails = CREATEOBJECT("Collection")
	loMails.Add("ana@example.com")
	Same(Of(poApi.Invoices.Email(loFactura.id, loMails, "Hola"), "to.1"), "ana@example.com")
	Same(Of(poApi.Invoices.Email(loFactura.id, "ana@example.com"), "sent"), .T.)
	Same(Of(poApi.Invoices.VoidAndWait(loFactura.id, .F., 10, 0.01), "invoiceType"), NOTA_CREDITO_C)
	pcId = loFactura.id
	loError = Fails("poApi.Invoices.Void(pcId)", "ApiError")
	Same(loError.Status, 409)
	Same(EMPTY(loError.Body.creditNoteId), .F.)
ENDPROC

PROCEDURE T_webhooks_administrar
	LOCAL loCreado, loHeaders, lnIndex, llFound, loLista, loEvents
	PRIVATE poHook
	loEvents = CREATEOBJECT("Collection")
	loEvents.Add("invoice.completed")
	loHeaders = CREATEOBJECT("FacturearObject", "X-Origen", "fox")
	poHook = CREATEOBJECT("FacturearObject", "url", "https://example.com/facturear", "events", loEvents, "headers", loHeaders)
	Same(Of(Fails("poApi.Webhooks.Create(poHook)", "ApiError"), "Code"), "TEST_KEY_READ_ONLY")
	poApi = CREATEOBJECT("Facturear", "prod_sk_mock", MOCK)
	loCreado = poApi.Webhooks.Create(poHook)
	Same(loCreado.secret, "whsec_mock")
	Same(loCreado.headers.X_Origen, "fox")
	Same(Of(poApi.Webhooks.Update(loCreado.id, CREATEOBJECT("FacturearObject", "isActive", .F., "headers", .NULL.)), "isActive"), .F.)
	loLista = poApi.Webhooks.List()
	FOR lnIndex = 1 TO loLista.Count
		llFound = llFound OR loLista.Item(lnIndex).id == loCreado.id
	ENDFOR
	Same(llFound, .T.)
	Same(Of(poApi.Webhooks.Delete(loCreado.id), "success"), .T.)
	Fails("poApi.Webhooks.Delete('')", "FacturearError")
ENDPROC

PROCEDURE T_webhooks_verificar_la_firma
	LOCAL loAviso, laBad[7], lnIndex
	PRIVATE pcBody, pcSignature
	pcBody = '{"id":"evt_1","event":"invoice.completed","nota":"' + CHR(195) + CHR(177) + '"}'
	pcSignature = "t=1700000000,v1=2f31fa4796029b784fe9935a545ef51042e48ecc01c8635cd97ccb195532bbfa"
	loAviso = FacturearVerifyWebhook(pcBody, pcSignature, "whsec_test", .F., 1700000100)
	Same(loAviso.id, "evt_1")
	Same(loAviso.nota, CHR(241))
	Same(Of(FacturearVerifyWebhook(pcBody, "t=1700000000, v1=00, " + SUBSTR(pcSignature, 14), "whsec_test", 300, 1700000100), "id"), "evt_1")
	Same(Of(FacturearVerifyWebhook(pcBody, pcSignature, "whsec_test", 0), "id"), "evt_1")
	Fails("FacturearVerifyWebhook(pcBody + ' ', pcSignature, 'whsec_test', .F., 1700000100)", "WebhookSignatureError")
	Fails("FacturearVerifyWebhook(pcBody, pcSignature, 'whsec_otro', .F., 1700000100)", "WebhookSignatureError")
	Fails("FacturearVerifyWebhook(pcBody, pcSignature, '', .F., 1700000100)", "WebhookSignatureError")
	Fails("FacturearVerifyWebhook(pcBody, pcSignature, 'whsec_test', .F., 1700000301)", "WebhookSignatureError")
	Fails("FacturearVerifyWebhook(pcBody, pcSignature, 'whsec_test', .F., 1699999699)", "WebhookSignatureError")
	Fails("FacturearVerifyWebhook(pcBody, pcSignature, 'whsec_test')", "WebhookSignatureError")
	laBad[1] = .NULL.
	laBad[2] = ""
	laBad[3] = "t=1700000000"
	laBad[4] = "v1=00"
	laBad[5] = "t=x,v1=zz"
	laBad[6] = "t=1700000000,v1="
	laBad[7] = .F.
	FOR lnIndex = 1 TO ALEN(laBad)
		pcSignature = laBad[lnIndex]
		Fails("FacturearVerifyWebhook(pcBody, pcSignature, 'whsec_test', .F., 1700000100)", "WebhookSignatureError")
	ENDFOR
	Same(ABS(FacturearUnixTime() - VAL(FILETOSTR(pcRoot + "test\now.txt"))) < 600, .T.)
ENDPROC

PROCEDURE T_si_falla_el_seguimiento_el_error_conserva_la_clave
	LOCAL laFailures[5], laKinds[5], lnIndex, lcScript, loCalls, loError
	laFailures[1] = '{"cut":true}'
	laKinds[1] = "ConnectionError"
	laFailures[2] = '{"status":500}'
	laKinds[2] = "ApiError"
	laFailures[3] = '{"body":"<html>"}'
	laKinds[3] = "ApiError"
	laFailures[4] = '{"body":"{\"status\":\"completed\",\"items\":[]}"}'
	laKinds[4] = "FacturearError"
	laFailures[5] = '{"body":"{\"status\":\"completed\",\"items\":[7]}"}'
	laKinds[5] = "InvoiceRejectedError"
	FOR lnIndex = 1 TO ALEN(laFailures)
		Script("[" + Queued() + "," + laFailures[lnIndex] + "]", 0)
		loError = Fails("poApi.Invoices.CreateAndWait(Factura(1), 'pedido-7')", laKinds[lnIndex])
		Same(loError.IdempotencyKey, "pedido-7")
		lcScript = Script("[" + Queued() + "," + laFailures[lnIndex] + "]", 0)
		loError = Fails("poApi.Invoices.VoidAndWait('inv_1')", laKinds[lnIndex])
		loCalls = Calls(lcScript)
		Same(LEN(loError.IdempotencyKey), 36)
		Same(loError.IdempotencyKey, loCalls.Item(1).headers.idempotency_key)
	ENDFOR
	* Encolada, pero la respuesta no dice en que lote: tambien tiene que quedar la clave
	Script('[{"body":"{}"}]', 0)
	Same(Of(Fails("poApi.Invoices.CreateAndWait(Factura(1), 'pedido-7')", "ApiError"), "IdempotencyKey"), "pedido-7")
ENDPROC

PROCEDURE T_una_clave_invalida_no_se_manda
	LOCAL laBad[7], lnIndex, lcScript
	PRIVATE puKey
	lcScript = Script("[]", 0)
	laBad[1] = ""
	laBad[2] = "    "
	laBad[3] = CHR(241)
	laBad[4] = "a" + CHR(10) + "b"
	laBad[5] = REPLICATE("x", 256)
	laBad[6] = .NULL.
	laBad[7] = 1041
	FOR lnIndex = 1 TO ALEN(laBad)
		puKey = laBad[lnIndex]
		Same("idempotencyKey" $ Of(Fails("poApi.Invoices.Create(Factura(1), puKey)", "FacturearError"), "Message"), .T.)
		Same("idempotencyKey" $ Of(Fails("poApi.Invoices.VoidAndWait('inv_1', puKey)", "FacturearError"), "Message"), .T.)
	ENDFOR
	Same(Of(Calls(lcScript), "Count"), 0)
ENDPROC

PROCEDURE T_la_api_key_no_aparece_en_los_errores
	LOCAL loError, lcScript
	loError = Fails("CREATEOBJECT('Facturear', 'test_sk_se' + CHR(10) + 'creta')", "FacturearError")
	Same("creta" $ loError.Message, .F.)
	Same("Falta la API key" $ Of(Fails("CREATEOBJECT('Facturear', ' ')", "FacturearError"), "Message"), .T.)
	Same("Falta la API key" $ Of(Fails("CREATEOBJECT('Facturear')", "FacturearError"), "Message"), .T.)
	Same(PEMSTATUS(poApi, "cApiKey", 5) AND TYPE("poApi.cApiKey") == "C", .F.)
	poApi = CREATEOBJECT("Facturear", " test_sk_mock" + CHR(13) + CHR(10), SCRIPTED)
	lcScript = Script('[{"body":"[]"}]', 0, .T.)
	Same(Of(poApi.Webhooks.List(), "Count"), 0)
	Same(Of(Calls(lcScript), "1.headers.x_api_key"), "test_sk_mock")
ENDPROC

PROCEDURE T_respuestas_raras
	LOCAL loError, lcScript
	Script('[{"body":"<html>"}]', 0)
	loError = Fails("poApi.Invoices.Create(Factura(1), 'k')", "ApiError")
	Same(loError.Code, "http_200")
	Same(loError.IdempotencyKey, "k")
	Script('[{"body":"7"}]', 0)
	Same(Of(Fails("poApi.Invoices.List()", "ApiError"), "Code"), "http_200")
	Script('[{"body":""}]', 0)
	Same(Of(Fails("poApi.Invoices.List()", "ApiError"), "Code"), "http_200")
	lcScript = Script('[{"status":302,"headers":{"Location":"https://example.com"}}]', 3)
	Same(Of(Fails("poApi.Invoices.List()", "ApiError"), "Code"), "http_302")
	Same(Of(Calls(lcScript), "Count"), 1)
	Script('[{"status":502}]', 0)
	Same(Of(Fails("poApi.Invoices.List()", "ApiError"), "Code"), "http_502")
	Script('[{"status":429}]', 3)
	Same(Of(Fails("poApi.Invoices.List()", "ApiError"), "Status"), 429)
ENDPROC

PROCEDURE T_un_post_sin_clave_no_se_repite
	LOCAL lcScript
	lcScript = Script('[{"status":503},{"status":503},{"cut":true}]', 3)
	Same(Of(Fails("poApi.Invoices.Email('inv_1', 'ana@example.com')", "ApiError"), "Status"), 503)
	Same(Of(Fails("poApi.Request('post', '/api/invoices/inv_1/email')", "ApiError"), "Status"), 503)
	Fails("poApi.Request(' Post ', '/api/invoices/inv_1/email')", "ConnectionError")
	Same(Of(Calls(lcScript), "Count"), 3)
ENDPROC

PROCEDURE T_un_409_en_curso_se_reintenta_con_la_misma_clave
	LOCAL lcScript, loCalls
	lcScript = Script('[{"status":409,"body":"{\"code\":\"IDEMPOTENCY_KEY_IN_PROGRESS\"}","headers":{"Retry-After":"0"}},' + Queued() + ']', 1)
	Same(Of(poApi.Invoices.Create(Factura(1)), "batchId"), "bat_1")
	loCalls = Calls(lcScript)
	Same(LEN(loCalls.Item(1).headers.idempotency_key), 36)
	Same(loCalls.Item(1).headers.idempotency_key, loCalls.Item(2).headers.idempotency_key)
	Same(loCalls.Item(1).body, loCalls.Item(2).body)
	Same(loCalls.Item(1).headers.user_agent, "facturear-foxpro/0.1.0")
	Same(loCalls.Item(1).headers.content_type, "application/json")
	Same(loCalls.Item(1).headers.accept, "application/json")
ENDPROC

PROCEDURE T_motivos_de_un_item_con_error
	LOCAL loMessages
	loMessages = Motivos('{"responseBody":{"errorMessages":["a","b"]}}')
	Same(loMessages.Count, 2)
	Same(loMessages.Item(2), "b")
	Same(Of(Motivos('{"responseBody":{"errorMessages":"a"}}'), "1"), "a")
	Same(Of(Motivos('{"responseBody":{"errorMessages":[],"error":"b"}}'), "1"), "b")
	Same(Of(Motivos('{"responseBody":{"errorMessages":[{"code":1,"msg":"x"}]}}'), "1"), "code: 1, msg: x")
	Same(Of(Motivos('{"responseBody":null}'), "Count"), 0)
ENDPROC

PROCEDURE T_json_numeros_y_textos
	LOCAL lnPass, loFactura, loAll, lcPoint, loEx
	FOR lnPass = 1 TO 2
		* La segunda vuelta usa la configuracion argentina: coma decimal y otros SET que cambian como se ve un numero
		IF lnPass = 2
			SET POINT TO ","
			SET SEPARATOR TO "."
			SET DECIMALS TO 0
			SET FIXED ON
			SET EXACT ON
		ENDIF
		TRY
			Same(FacturearNumber(0.1 + 0.2), "0.3")
			Same(FacturearNumber(1210.5), "1210.5")
			Same(FacturearNumber(20111111112), "20111111112")
			Same(FacturearNumber(12100), "12100")
			Same(FacturearNumber(NTOM(99.95)), "99.95")
			Same(FacturearNumber(-0.5), "-0.5")
			Same(FacturearNumber(0), "0")
			Same(FacturearNumber(-0.0000001), "0")
			Same(FacturearNumber(1045.123456), "1045.123456")
			Same(FacturearNumber(999999999999.99), "999999999999.99")
			loAll = Parse('{"a":1210.5,"b":-0.25,"c":1.5e3,"d":25E-1,"e":20111111112,"f":0.1,"g":1234567.89,"h":0}')
			Same(loAll.a = 1210.5 AND loAll.b = -0.25 AND loAll.c = 1500 AND loAll.d = 2.5, .T.)
			Same(loAll.e = 20111111112 AND loAll.f = 0.1 AND loAll.g = 1234567.89 AND loAll.h = 0, .T.)
			Same(Of(poApi.Invoices.CreateAndWait(Factura(1210.55), .F., 10, 0.01), "amount"), 1210.55)
		CATCH TO loEx
			SET POINT TO "."
			SET EXACT OFF
			THROW Reason(loEx)
		FINALLY
			SET POINT TO "."
			SET SEPARATOR TO ","
			SET DECIMALS TO 2
			SET FIXED OFF
			SET EXACT OFF
		ENDTRY
	ENDFOR
	Fails("FacturearNumber(10 ^ 20)", "FacturearError")

	loFactura = Factura(121, 'Dijo "hola" \ ' + CHR(13) + CHR(10) + CHR(9) + CHR(1) + CHR(128))
	loFactura.cbteFch = DATE(2027, 1, 4)
	loFactura.invoiceType = FACTURA_B
	loFactura.AddIva(IVA_21, 100, 21)
	loFactura.AddEmail("a@example.com")
	loFactura.AddEmail("b@example.com")
	loFactura.Set("campoNuevo", .NULL.)
	loFactura.Set("docNro", 30111222)
	Same(FacturearJson(loFactura), '{"impTotal":121,"description":"Dijo \"hola\" \\ \r\n\t\u0001' + CHR(226) + CHR(130) + CHR(172) + '","docNro":30111222,' + ;
		'"emailTo":["a@example.com","b@example.com"],"invoiceType":6,"cbteFch":"20270104","iva":[{"id":5,"baseImp":100,"importe":21}],"campoNuevo":null}')
	loFactura = Factura(100)
	loFactura.AddItem("Silla", 2, 50, 0, 0, 100)
	loFactura.AddCbteAsoc(FACTURA_C, 3, 12, "20111111112", DATE(2027, 1, 4))
	loFactura.AddCbteAsoc(FACTURA_C, 3, 13)
	loFactura.AddTributo(99, "Otro", 100, 1.5, 1.5)
	loFactura.AddOpcional("2101", "x")
	loFactura.AddComprador(DOC_DNI, 30111222, 50)
	loFactura.AddActividad(620100)
	Same(FacturearJson(loFactura), '{"impTotal":100,"tributos":[{"id":99,"desc":"Otro","baseImp":100,"alic":1.5,"importe":1.5}],"opcionales":[{"id":"2101","valor":"x"}],' + ;
		'"compradores":[{"docTipo":96,"docNro":30111222,"porcentaje":50}],"actividades":[{"id":620100}],' + ;
		'"items":[{"description":"Silla","quantity":2,"unitPrice":50,"discount":0,"ivaRate":0,"subtotal":100}],' + ;
		'"cbtesAsoc":[{"tipo":11,"ptoVta":3,"nro":12,"cuit":"20111111112","cbteFch":"20270104"},{"tipo":11,"ptoVta":3,"nro":13}]}')

	loAll = Parse('{"s":"\u00d1and\u00fa \ud83d\ude00 \"\\\/\b\f\n\r\t","u":"' + CHR(195) + CHR(145) + '","vacio":"","l":[],"o":{},"x-y":{"1a":[[1,2],{"b":null}]},"t":true,"f":false}')
	Same(loAll.s, CHR(209) + "and" + CHR(250) + ' ? "\/' + CHR(8) + CHR(12) + CHR(10) + CHR(13) + CHR(9))
	Same(loAll.u, CHR(209))
	Same(LEN(loAll.vacio), 0)
	Same(loAll.l.Count, 0)
	Same(loAll.x_y._1a.Item(1).Item(2), 2)
	Same(ISNULL(loAll.x_y._1a.Item(2).b), .T.)
	Same(loAll.t AND NOT loAll.f, .T.)
	Same(FacturearValue(loAll, "o.nada.de.nada", "x"), "x")
	Same(ISNULL(FacturearValue(loAll, "o.nada")), .T.)
	Same(LEN(Of(Parse('["' + REPLICATE("a", 5000) + '"]'), "1")), 5000)
ENDPROC

PROCEDURE T_json_mal_formado
	LOCAL laBad[1], lnIndex
	FOR lnIndex = 1 TO ALINES(laBad, '{|[|[1,]|{"a"}|{"a":}|{"a":1,}|{a:1}|["a|[1 2]|[tru]|[1.]|[.5]|[-]|[1e]|["\x"]|["\u12"]|{} x|[1]]|<html>||null|7', 0, "|")
		Same(ISNULL(FacturearTryParse(laBad[lnIndex])), .T.)
	ENDFOR
ENDPROC

PROCEDURE T_facturas_desde_un_cursor
	LOCAL loFila, lcScript
	PRIVATE poFila
	CREATE CURSOR ventas (impTotal N(12,2), docNro N(11), clientName C(20), cbteFch D, fchVtoPago D, ptoVta I NULL)
	INSERT INTO ventas VALUES (1210.50, 20111111112, "Juan", DATE(2027, 1, 4), {}, .NULL.)
	SCATTER NAME loFila
	Same(FacturearJson(loFila) == '{"cbteFch":"20270104","clientName":"Juan","docNro":20111111112,"impTotal":1210.5}', .T.)
	poFila = loFila
	ADDPROPERTY(poFila, "cliente", "x")
	Same("CLIENTE" $ Of(Fails("FacturearJson(poFila)", "FacturearError"), "Message"), .T.)
	USE IN ventas
	Fails("FacturearJson(_SCREEN)", "FacturearError")
ENDPROC

PROCEDURE T_la_clave_generada_es_un_uuid_v4
	LOCAL lcUuid
	lcUuid = FacturearUuid()
	Same(LEN(lcUuid), 36)
	Same(SUBSTR(lcUuid, 15, 1), "4")
	Same(SUBSTR(lcUuid, 20, 1) $ "89ab", .T.)
	Same(FacturearUuid() == lcUuid, .F.)
ENDPROC

PROCEDURE T_el_cliente_se_libera_solo
	PRIVATE pnDestroyed
	LOCAL loTestigo
	pnDestroyed = 0
	loTestigo = CREATEOBJECT("Testigo", "test_sk_mock", MOCK)
	loTestigo.Invoices.Create(Factura(1))
	RELEASE loTestigo
	Same(pnDestroyed, 1)
ENDPROC

PROCEDURE T_ejemplos
	LOCAL lcCode, lcOut, laFiles[1], lnIndex
	FOR lnIndex = 1 TO ADIR(laFiles, pcRoot + "examples\*.prg")
		lcOut = pcRoot + "test\salida.txt"
		lcCode = FILETOSTR(pcRoot + "examples\" + laFiles[lnIndex, 1])
		lcCode = STRTRAN(lcCode, 'SET PROCEDURE TO facturear ADDITIVE', "")
		lcCode = STRTRAN(lcCode, 'CREATEOBJECT("Facturear")', 'CREATEOBJECT("Facturear", "test_sk_mock", "' + MOCK + '")')
		lcCode = STRTRAN(lcCode, '"factura.pdf"', 'pcRoot + "test\factura.pdf"')
		SET ALTERNATE TO (lcOut)
		SET ALTERNATE ON
		EXECSCRIPT(lcCode)
		SET ALTERNATE OFF
		SET ALTERNATE TO
		lcOut = FILETOSTR(lcOut)
		Same(IIF("EMITIR" $ UPPER(laFiles[lnIndex, 1]), "75123456789012" $ lcOut, "Pedido 1041" $ lcOut AND "Pedido 1042" $ lcOut AND "inv_" $ lcOut), .T.)
	ENDFOR
	Same(LEFT(FILETOSTR(pcRoot + "test\factura.pdf"), 5), "%PDF-")
ENDPROC

*-- Ejecuta el codigo del README, en orden y sin cambiarlo salvo la clave, el servidor y el include
PROCEDURE T_el_codigo_del_readme
	LOCAL lcReadme, lcCode, lnBlock, lcClave, lcCuerpo, lcFirma
	PRIVATE loApi, loDatos, loFactura, loCae, loFacturas, loFila, loLote, loPagina, loAviso, lnI, loEx, loError
	STORE .NULL. TO loApi, loDatos, loFactura, loCae, loFacturas, loFila, loLote, loPagina, loAviso, lnI, loEx, loError
	lcReadme = STRCONV(FILETOSTR(pcRoot + "README.md"), 11)
	CREATE CURSOR pedidos (numero I)
	INSERT INTO pedidos VALUES (1041)
	CREATE CURSOR pendientes (impTotal N(12,2), description C(40), clientName C(40) NULL)
	INSERT INTO pendientes VALUES (100.50, "Uno", "Juan")
	INSERT INTO pendientes VALUES (200, "Dos", .NULL.)
	lnBlock = 1
	lcCode = STREXTRACT(lcReadme, "```foxpro", "```", 1)
	DO WHILE NOT EMPTY(lcCode)
		lcCode = STRTRAN(lcCode, "SET PROCEDURE TO facturear ADDITIVE", "")
		lcCode = STRTRAN(lcCode, 'CREATEOBJECT("Facturear")', 'CREATEOBJECT("Facturear", "test_sk_mock", "' + MOCK + '")')
		lcCode = STRTRAN(lcCode, "#INCLUDE facturear.h", "#INCLUDE " + pcRoot + "src\facturear.h")
		lcCode = STRTRAN(lcCode, '"factura.pdf"', 'pcRoot + "test\factura.pdf"')
		lcCode = STRTRAN(lcCode, "lcClave", '"pedido-readme"')
		lcCode = STRTRAN(lcCode, '"pedidos-2027-01-04"', '"pedidos-readme"')
		lcCode = STRTRAN(lcCode, "lcCuerpo", "'{" + '"id":"evt_1","event":"invoice.completed"' + "}'")
		lcCode = STRTRAN(lcCode, "lcFirma", "FirmaDePrueba()")
		lcCode = STRTRAN(lcCode, 'GETENV("FACTUREAR_WEBHOOK_SECRET")', '"whsec_test"')
		EXECSCRIPT(lcCode)
		lnBlock = lnBlock + 1
		lcCode = STREXTRACT(lcReadme, "```foxpro", "```", lnBlock)
	ENDDO
	Same(lnBlock > 8, .T.)
	Same(loLote.status, "completed")
	Same(loLote.successfulItems, 2)
	Same(BETWEEN(loPagina.invoices.Count, 1, 5), .T.)
	Same(ISNULL(loError), .T.)
	Same(loAviso.id, "evt_1")
ENDPROC

*-- Ayudas

FUNCTION FirmaDePrueba
	LOCAL lcTime
	lcTime = LTRIM(STR(FacturearUnixTime(), 12))
	RETURN "t=" + lcTime + ",v1=" + FacturearHmacSha256("whsec_test", lcTime + "." + '{"id":"evt_1","event":"invoice.completed"}')
ENDFUNC

FUNCTION Factura
	LPARAMETERS tnTotal, tcDescription
	LOCAL loFactura
	loFactura = CREATEOBJECT("FacturearInvoice")
	loFactura.impTotal = tnTotal
	IF VARTYPE(tcDescription) == "C"
		loFactura.description = tcDescription
	ENDIF
	RETURN loFactura
ENDFUNC

FUNCTION Reason
	LPARAMETERS toEx
	DO WHILE VARTYPE(toEx.UserValue) == "O"
		toEx = toEx.UserValue
	ENDDO
	RETURN IIF(VARTYPE(toEx.UserValue) == "C" AND NOT EMPTY(toEx.UserValue), toEx.UserValue, ;
		toEx.Message + " [" + toEx.Procedure + ":" + LTRIM(STR(toEx.LineNo)) + "] " + toEx.LineContents)
ENDFUNC

FUNCTION Queued
	RETURN '{"body":"{\"status\":\"processing\",\"batchId\":\"bat_1\"}"}'
ENDFUNC

*-- Apunta poApi a una lista de respuestas y devuelve el nombre del guion
FUNCTION Script
	LPARAMETERS tcAnswers, tnRetries, tlKeepApi
	LOCAL lcName, loHttp
	pnScript = pnScript + 1
	lcName = "s" + LTRIM(STR(pnScript))
	loHttp = CREATEOBJECT("WinHttp.WinHttpRequest.5.1")
	loHttp.Open("PUT", SCRIPTED + "/__script/" + lcName, .F.)
	loHttp.Send(CREATEBINARY(tcAnswers))
	IF NOT tlKeepApi
		poApi = CREATEOBJECT("Facturear", "test_sk_mock")
	ENDIF
	poApi.BaseUrl = SCRIPTED + "/" + lcName + "/"
	poApi.MaxRetries = tnRetries
	RETURN lcName
ENDFUNC

PROCEDURE Same
	LPARAMETERS tuActual, tuExpected
	IF NOT VARTYPE(tuActual) == VARTYPE(tuExpected) OR NOT tuActual == tuExpected
		THROW "se esperaba " + TRANSFORM(tuExpected) + " y salio " + TRANSFORM(tuActual) + " (linea " + LTRIM(STR(LINENO())) + " de " + PROGRAM(PROGRAM(-1) - 1) + ")"
	ENDIF
ENDPROC

PROCEDURE Write
	LPARAMETERS tcLine
	STRTOFILE(tcLine + CHR(13) + CHR(10), pcLog, 1)
ENDPROC

FUNCTION Calls
	LPARAMETERS tcName
	LOCAL loHttp
	loHttp = CREATEOBJECT("WinHttp.WinHttpRequest.5.1")
	loHttp.Open("GET", SCRIPTED + "/__calls/" + tcName, .F.)
	loHttp.Send()
	RETURN Parse(loHttp.ResponseText)
ENDFUNC

FUNCTION Parse
	LPARAMETERS tcJson
	LOCAL loValue
	loValue = FacturearTryParse(tcJson)
	IF ISNULL(loValue)
		THROW "No se pudo leer: " + tcJson
	ENDIF
	RETURN loValue
ENDFUNC

FUNCTION Fails
	LPARAMETERS tcExpression, tcKind
	LOCAL loEx, loError
	loError = .NULL.
	TRY
		EVALUATE(tcExpression)
	CATCH TO loEx
		loError = loEx.UserValue
		IF NOT VARTYPE(loError) == "O"
			THROW tcExpression + " fallo con " + Reason(loEx)
		ENDIF
	ENDTRY
	IF ISNULL(loError)
		THROW tcExpression + " no fallo"
	ENDIF
	IF NOT loError.Kind == tcKind
		THROW tcExpression + ": se esperaba " + tcKind + " y salio " + loError.Kind + ": " + loError.Message
	ENDIF
	RETURN loError
ENDFUNC

FUNCTION Motivos
	LPARAMETERS tcItem
	RETURN FacturearErrorMessagesOf(Parse(tcItem))
ENDFUNC

*-- FoxPro no lee una propiedad del resultado de una funcion o un metodo propio: Of(Fails(...), "Body.details.1.message")
FUNCTION Of
	LPARAMETERS tuValue, tcPath
	LOCAL laNames[1], lnIndex
	FOR lnIndex = 1 TO ALINES(laNames, tcPath, 1, ".")
		IF ISDIGIT(laNames[lnIndex])
			tuValue = tuValue.Item(VAL(laNames[lnIndex]))
		ELSE
			tuValue = GETPEM(tuValue, laNames[lnIndex])
		ENDIF
	ENDFOR
	RETURN tuValue
ENDFUNC

DEFINE CLASS Testigo AS Facturear
	PROCEDURE Destroy
		pnDestroyed = pnDestroyed + 1
	ENDPROC
ENDDEFINE
