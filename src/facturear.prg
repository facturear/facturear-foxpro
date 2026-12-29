* facturear.prg - SDK de facture.ar para Visual FoxPro 9
* Emite facturas electronicas de ARCA (ex AFIP) con CAE. https://github.com/facturear/facturear-foxpro
*
*   SET PROCEDURE TO facturear ADDITIVE
*   loApi = CREATEOBJECT("Facturear")            && lee FACTUREAR_API_KEY
*   loDatos = CREATEOBJECT("FacturearInvoice")
*   loDatos.impTotal = 15000
*   loFactura = loApi.Invoices.CreateAndWait(loDatos)
*
* Todos los errores salen con THROW: en el CATCH TO loEx, loEx.UserValue es un FacturearError.
* El archivo es ASCII puro: los acentos de los mensajes se arman con CHR().

#DEFINE FACTUREAR_VERSION "0.1.0"
#DEFINE FACTUREAR_KEYS_URL "https://www.facture.ar/app/api-keys"
#DEFINE A_ACUTE CHR(225)
#DEFINE E_ACUTE CHR(233)
#DEFINE I_ACUTE CHR(237)
#DEFINE O_ACUTE CHR(243)

RETURN

*-- Cliente de la API. La clave define el entorno: test_sk_ prueba, prod_sk_ emite de verdad.
DEFINE CLASS Facturear AS Custom
	BaseUrl = "https://www.facture.ar"
	TimeoutSeconds = 30		&& tiempo maximo de cada pedido
	MaxRetries = 3			&& reintentos ante cortes, 5xx y 429
	HIDDEN cApiKey
	cApiKey = ""

	ADD OBJECT Invoices AS FacturearInvoices
	ADD OBJECT Batches AS FacturearBatches
	ADD OBJECT Webhooks AS FacturearWebhooks

	*-- Sin tcApiKey usa la variable de entorno FACTUREAR_API_KEY
	PROCEDURE Init
		LPARAMETERS tcApiKey, tcBaseUrl
		LOCAL lcKey
		lcKey = IIF(VARTYPE(tcApiKey) == "C", tcApiKey, GETENV("FACTUREAR_API_KEY"))
		lcKey = ALLTRIM(lcKey, 0, " ", CHR(9), CHR(10), CHR(13))
		IF EMPTY(lcKey)
			THROW FacturearNewError("FacturearError", "Falta la API key. Creala en " + FACTUREAR_KEYS_URL + " y pasala al crear el objeto o en FACTUREAR_API_KEY.")
		ENDIF
		IF NOT FacturearIsPrintable(lcKey)
			THROW FacturearNewError("FacturearError", "La API key tiene caracteres inv" + A_ACUTE + "lidos. Copiala de nuevo desde " + FACTUREAR_KEYS_URL)
		ENDIF
		THIS.cApiKey = lcKey
		IF VARTYPE(tcBaseUrl) == "C" AND NOT EMPTY(tcBaseUrl)
			THIS.BaseUrl = ALLTRIM(tcBaseUrl)
		ENDIF
	ENDPROC

	*-- Un pedido a la API, con reintentos. Sirve para operaciones que el SDK todavia no cubre.
	*-- Devuelve un objeto con Status, Headers y Data (los bytes de la respuesta).
	PROCEDURE Request
		LPARAMETERS tcMethod, tcPath, toQuery, tuBody, tcIdempotencyKey, tcAccept
		LOCAL lcMethod, lcUrl, lcKey, lcAccept, lcBody, llHasBody, llRepeatable, lnRetries, lnAttempt, llLast
		LOCAL loResponse, lcCause, loProblem, lcCode, lcRetryAfter, llWaitKnown, llRetry, loError
		lcMethod = UPPER(ALLTRIM(tcMethod))
		lcKey = THIS.CheckKey(tcIdempotencyKey)
		lcAccept = IIF(VARTYPE(tcAccept) == "C", tcAccept, "application/json")
		llHasBody = VARTYPE(tuBody) == "O"
		lcBody = IIF(llHasBody, FacturearJson(tuBody), "")
		lcUrl = RTRIM(ALLTRIM(THIS.BaseUrl), 0, "/") + tcPath + FacturearQuery(toQuery)
		* Un POST sin clave podria repetir la operacion: ese no se reintenta ante un corte o un 5xx
		llRepeatable = NOT (lcMethod == "POST") OR NOT EMPTY(lcKey)
		lnRetries = MAX(0, INT(THIS.MaxRetries))

		FOR lnAttempt = 0 TO lnRetries
			llLast = lnAttempt >= lnRetries
			lcCause = ""
			loResponse = THIS.Send(lcMethod, lcUrl, llHasBody, lcBody, lcKey, lcAccept, @lcCause)
			IF ISNULL(loResponse)
				IF llLast OR NOT llRepeatable
					loError = FacturearNewError("ConnectionError", "No hubo respuesta de " + STREXTRACT(lcUrl + "/", "://", "/"), lcKey)
					loError.Cause = lcCause
					THROW loError
				ENDIF
				FacturearPause(THIS.Backoff(lnAttempt))
				LOOP
			ENDIF
			IF BETWEEN(loResponse.Status, 200, 299)
				EXIT
			ENDIF

			loProblem = FacturearTryParse(loResponse.Data)
			lcCode = FacturearText(FacturearValue(loProblem, "code"))
			lcCode = IIF(EMPTY(lcCode), "http_" + FacturearNumber(loResponse.Status), lcCode)
			lcRetryAfter = ALLTRIM(FacturearHeader(loResponse.Headers, "Retry-After"))
			llWaitKnown = NOT EMPTY(lcRetryAfter) AND EMPTY(CHRTRAN(lcRetryAfter, "0123456789", ""))
			llRetry = (loResponse.Status = 429 AND llWaitKnown) ;
				OR (loResponse.Status = 409 AND lcCode == "IDEMPOTENCY_KEY_IN_PROGRESS") ;
				OR (loResponse.Status >= 500 AND llRepeatable)
			IF llLast OR NOT llRetry
				THROW THIS.ApiError(loResponse.Status, lcCode, loProblem, lcKey)
			ENDIF
			FacturearPause(IIF(llWaitKnown, MIN(VAL(LEFT(lcRetryAfter, 9)), 60), THIS.Backoff(lnAttempt)))
		ENDFOR
		RETURN loResponse
	ENDPROC

	*-- Igual que Request, con la respuesta JSON ya leida
	PROCEDURE Json
		LPARAMETERS tcMethod, tcPath, toQuery, tuBody, tcIdempotencyKey
		LOCAL loResponse
		loResponse = THIS.Request(tcMethod, tcPath, toQuery, tuBody, tcIdempotencyKey)
		RETURN THIS.Decode(loResponse, THIS.CheckKey(tcIdempotencyKey))
	ENDPROC

	*-- Un pedido que encola facturas: siempre lleva clave, la tuya o un UUID
	PROCEDURE Queue
		LPARAMETERS tcMethod, tcPath, tuBody, tcIdempotencyKey
		LOCAL lcKey, loResponse, loQueued, loError
		lcKey = THIS.CheckKey(tcIdempotencyKey)
		lcKey = IIF(EMPTY(lcKey), FacturearUuid(), lcKey)
		loResponse = THIS.Request(tcMethod, tcPath, .NULL., tuBody, lcKey)
		loQueued = THIS.Decode(loResponse, lcKey)
		IF NOT VARTYPE(FacturearValue(loQueued, "batchId")) == "C"
			loError = FacturearNewError("ApiError", "La respuesta no trae el lote", lcKey)
			loError.Status = loResponse.Status
			loError.Code = "http_" + FacturearNumber(loResponse.Status)
			loError.Body = loQueued
			THROW loError
		ENDIF
		ADDPROPERTY(loQueued, "idempotencyKey", lcKey)
		ADDPROPERTY(loQueued, "replayed", LOWER(ALLTRIM(FacturearHeader(loResponse.Headers, "Idempotent-Replayed"))) == "true")
		RETURN loQueued
	ENDPROC

	*-- "" si no se paso ninguna. Una clave vacia, .NULL. o de otro tipo es un error, nunca "sin clave".
	HIDDEN PROCEDURE CheckKey
		LPARAMETERS tcKey
		LOCAL lcKey
		IF VARTYPE(tcKey) == "L" AND NOT tcKey
			RETURN ""
		ENDIF
		* Los campos Character vienen con espacios al final
		lcKey = IIF(VARTYPE(tcKey) == "C", ALLTRIM(tcKey), "")
		IF EMPTY(lcKey) OR LEN(lcKey) > 255 OR NOT FacturearIsPrintable(lcKey)
			THROW FacturearNewError("FacturearError", "idempotencyKey tiene que ser un texto de entre 1 y 255 caracteres ASCII imprimibles")
		ENDIF
		RETURN lcKey
	ENDPROC

	HIDDEN PROCEDURE Decode
		LPARAMETERS toResponse, tcKey
		LOCAL loBody
		loBody = FacturearTryParse(toResponse.Data)
		IF ISNULL(loBody)
			THROW THIS.ApiError(toResponse.Status, "http_" + FacturearNumber(toResponse.Status), .NULL., tcKey, "La respuesta no es JSON")
		ENDIF
		RETURN loBody
	ENDPROC

	HIDDEN PROCEDURE ApiError
		LPARAMETERS tnStatus, tcCode, toBody, tcKey, tcMessage
		LOCAL lcMessage, loError
		lcMessage = IIF(VARTYPE(tcMessage) == "C", tcMessage, "")
		lcMessage = IIF(EMPTY(lcMessage), FacturearText(FacturearValue(toBody, "detail")), lcMessage)
		lcMessage = IIF(EMPTY(lcMessage), FacturearText(FacturearValue(toBody, "message")), lcMessage)
		lcMessage = IIF(EMPTY(lcMessage), FacturearText(FacturearValue(toBody, "error")), lcMessage)
		lcMessage = IIF(EMPTY(lcMessage), "HTTP " + FacturearNumber(tnStatus), lcMessage)
		loError = FacturearNewError("ApiError", lcMessage, tcKey)
		loError.Status = tnStatus
		loError.Code = tcCode
		loError.Resolution = FacturearText(FacturearValue(toBody, "resolution"))
		loError.Body = toBody
		RETURN loError
	ENDPROC

	*-- .NULL. si no hubo respuesta; el motivo queda en tcCause
	HIDDEN PROCEDURE Send
		LPARAMETERS tcMethod, tcUrl, tlHasBody, tcBody, tcKey, tcAccept, tcCause
		LOCAL loHttp, loResponse, loEx, lnTimeout, luData
		loResponse = .NULL.
		lnTimeout = INT(THIS.TimeoutSeconds * 1000)
		loHttp = CREATEOBJECT("WinHttp.WinHttpRequest.5.1")
		TRY
			loHttp.Open(tcMethod, tcUrl, .F.)
			loHttp.SetTimeouts(lnTimeout, lnTimeout, lnTimeout, lnTimeout)
			loHttp.Option(6) = .F.		&& no sigue redirecciones: la clave no sale a otro servidor
			loHttp.Option(9) = 2048		&& TLS 1.2: Windows 7 y 8 no lo activan solos
			loHttp.SetRequestHeader("x-api-key", THIS.cApiKey)
			loHttp.SetRequestHeader("Accept", tcAccept)
			loHttp.SetRequestHeader("User-Agent", "facturear-foxpro/" + FACTUREAR_VERSION)
			IF NOT EMPTY(tcKey)
				loHttp.SetRequestHeader("Idempotency-Key", tcKey)
			ENDIF
			IF tlHasBody
				loHttp.SetRequestHeader("Content-Type", "application/json")
				loHttp.Send(CREATEBINARY(tcBody))
			ELSE
				loHttp.Send()
			ENDIF
			loResponse = CREATEOBJECT("Empty")
			ADDPROPERTY(loResponse, "Status", loHttp.Status)
			ADDPROPERTY(loResponse, "Headers", loHttp.GetAllResponseHeaders())
			luData = loHttp.ResponseBody
			ADDPROPERTY(loResponse, "Data", IIF(VARTYPE(luData) $ "CQ", "" + luData, ""))
		CATCH TO loEx
			IF NOT BETWEEN(loEx.ErrorNo, 1426, 1429)
				THROW loEx
			ENDIF
			loResponse = .NULL.
			tcCause = loEx.Message
		ENDTRY
		RETURN loResponse
	ENDPROC

	*-- 0,5 s, 1 s, 2 s... hasta 8 s, con 25% de variacion
	HIDDEN PROCEDURE Backoff
		LPARAMETERS tnAttempt
		RETURN MIN(0.5 * 2 ^ MIN(tnAttempt, 10), 8) * (0.75 + MOD(INT(SECONDS() * 1000), 500) / 1000)
	ENDPROC
ENDDEFINE

DEFINE CLASS FacturearInvoices AS Custom
	*-- Encola una factura. Responde enseguida, antes que ARCA: el resultado llega al lote o por webhook.
	PROCEDURE Create
		LPARAMETERS toInvoice, tcIdempotencyKey
		RETURN THIS.Parent.Queue("POST", "/api/invoices", FacturearNeedObject(toInvoice), tcIdempotencyKey)
	ENDPROC

	*-- Encola de 1 a 500 facturas (una Collection) en un lote. La clave vale para el lote entero.
	PROCEDURE CreateBatch
		LPARAMETERS toInvoices, tcIdempotencyKey
		RETURN THIS.Parent.Queue("POST", "/api/invoices", FacturearNeedObject(toInvoices, .T.), tcIdempotencyKey)
	ENDPROC

	*-- Emite una factura y espera a ARCA. Devuelve la factura autorizada, o sale con
	*-- InvoiceRejectedError si la rechazo y BatchTimeoutError si tarda mas de tnWaitSeconds.
	PROCEDURE CreateAndWait
		LPARAMETERS toInvoice, tcIdempotencyKey, tnWaitSeconds, tnPollSeconds
		RETURN THIS.Parent.Batches.FirstInvoice(THIS.Create(toInvoice, tcIdempotencyKey), tnWaitSeconds, tnPollSeconds)
	ENDPROC

	*-- toParams: page, limit, status, cuit, cuitId, comprobante, tipo, receptor, search
	PROCEDURE List
		LPARAMETERS toParams
		RETURN THIS.Parent.Json("GET", "/api/invoices", toParams)
	ENDPROC

	PROCEDURE Get
		LPARAMETERS tcId
		RETURN THIS.Parent.Json("GET", "/api/invoices/" + FacturearId(tcId))
	ENDPROC

	*-- El PDF del comprobante: guardalo con STRTOFILE()
	PROCEDURE Pdf
		LPARAMETERS tcId
		LOCAL loResponse
		loResponse = THIS.Parent.Request("GET", "/api/invoices/" + FacturearId(tcId) + "/pdf", CREATEOBJECT("FacturearObject", "download", .T.), ;
			.F., .F., "application/pdf")
		RETURN loResponse.Data
	ENDPROC

	*-- La respuesta de ARCA en XML, tal como llego (UTF-8)
	PROCEDURE Xml
		LPARAMETERS tcId
		LOCAL loResponse
		loResponse = THIS.Parent.Request("GET", "/api/invoices/" + FacturearId(tcId) + "/xml", .NULL., .F., .F., "application/xml")
		RETURN loResponse.Data
	ENDPROC

	*-- Manda el PDF por mail. tuTo: una direccion o una Collection de hasta 5
	PROCEDURE Email
		LPARAMETERS tcId, tuTo, tcMessage
		LOCAL loBody
		loBody = CREATEOBJECT("FacturearObject", "to", tuTo)
		IF VARTYPE(tcMessage) == "C"
			loBody.Set("message", tcMessage)
		ENDIF
		RETURN THIS.Parent.Json("POST", "/api/invoices/" + FacturearId(tcId) + "/email", .NULL., loBody)
	ENDPROC

	*-- Anula la factura entera con una nota de credito. En produccion no se puede deshacer.
	PROCEDURE Void
		LPARAMETERS tcId, tcIdempotencyKey
		RETURN THIS.Parent.Queue("POST", "/api/invoices/" + FacturearId(tcId) + "/credit-note", .F., tcIdempotencyKey)
	ENDPROC

	*-- Anula la factura y espera la nota de credito autorizada
	PROCEDURE VoidAndWait
		LPARAMETERS tcId, tcIdempotencyKey, tnWaitSeconds, tnPollSeconds
		RETURN THIS.Parent.Batches.FirstInvoice(THIS.Void(tcId, tcIdempotencyKey), tnWaitSeconds, tnPollSeconds)
	ENDPROC
ENDDEFINE

DEFINE CLASS FacturearBatches AS Custom
	PROCEDURE Get
		LPARAMETERS tcId
		RETURN THIS.Parent.Json("GET", "/api/invoices/batches/" + FacturearId(tcId))
	ENDPROC

	*-- toParams: page, limit
	PROCEDURE List
		LPARAMETERS toParams
		RETURN THIS.Parent.Json("GET", "/api/invoices/batches", toParams)
	ENDPROC

	*-- Agrega facturas (una Collection) a un lote que todavia no termino
	PROCEDURE Add
		LPARAMETERS tcId, toInvoices, tcIdempotencyKey
		RETURN THIS.Parent.Queue("PATCH", "/api/invoices/batches/" + FacturearId(tcId), FacturearNeedObject(toInvoices, .T.), tcIdempotencyKey)
	ENDPROC

	*-- Vuelve a encolar un item en error, con los mismos datos. Hasta 5 veces por item.
	PROCEDURE RetryItem
		LPARAMETERS tcBatchId, tcItemId
		RETURN THIS.Parent.Json("POST", "/api/invoices/batches/" + FacturearId(tcBatchId) + "/items/" + FacturearId(tcItemId) + "/retry")
	ENDPROC

	*-- Espera a que el lote termine, con o sin errores. Por defecto, hasta 60 segundos.
	PROCEDURE Wait
		LPARAMETERS tcId, tnWaitSeconds, tnPollSeconds
		LOCAL lnWait, lnPoll, lnStart, lnElapsed, loBatch, lcStatus, loError
		lnWait = IIF(VARTYPE(tnWaitSeconds) == "N", tnWaitSeconds, 60)
		lnPoll = IIF(VARTYPE(tnPollSeconds) == "N", tnPollSeconds, 1)
		lnStart = SECONDS()
		DO WHILE .T.
			loBatch = THIS.Get(tcId)
			lcStatus = FacturearText(FacturearValue(loBatch, "status"))
			IF NOT (lcStatus == "pending" OR lcStatus == "processing")
				EXIT
			ENDIF
			lnElapsed = SECONDS() - lnStart
			lnElapsed = IIF(lnElapsed < 0, lnElapsed + 86400, lnElapsed)	&& paso la medianoche
			IF lnElapsed >= lnWait
				loError = FacturearNewError("BatchTimeoutError", "El lote " + ALLTRIM(tcId) + " no termin" + O_ACUTE + " a tiempo. " + ;
					"Seguilo con Batches.Wait() y no emitas la factura de nuevo: todav" + I_ACUTE + "a puede salir autorizada.")
				loError.BatchId = ALLTRIM(tcId)
				THROW loError
			ENDIF
			FacturearPause(MAX(0.001, MIN(lnPoll, lnWait - lnElapsed)))
		ENDDO
		RETURN loBatch
	ENDPROC

	*-- Uso interno: espera el lote y devuelve su primera factura
	PROCEDURE FirstInvoice
		LPARAMETERS toQueued, tnWaitSeconds, tnPollSeconds
		LOCAL loBatch, loItems, loItem, luInvoiceId, loInvoice, loMessages, loError, loEx
		loInvoice = .NULL.
		TRY
			loBatch = THIS.Wait(toQueued.batchId, tnWaitSeconds, tnPollSeconds)
			loItems = FacturearValue(loBatch, "items")
			IF NOT FacturearIsList(loItems) OR loItems.Count = 0
				THROW FacturearNewError("FacturearError", "El lote " + toQueued.batchId + " no tiene facturas")
			ENDIF
			loItem = loItems.Item(1)
			luInvoiceId = FacturearValue(loItem, "responseBody.invoiceId")
			IF NOT (FacturearText(FacturearValue(loItem, "status")) == "completed" AND VARTYPE(luInvoiceId) == "C")
				loMessages = FacturearErrorMessagesOf(loItem)
				loError = FacturearNewError("InvoiceRejectedError", FacturearJoin(loMessages, "La factura fue rechazada"))
				loError.Messages = loMessages
				loError.BatchId = toQueued.batchId
				loError.Item = loItem
				THROW loError
			ENDIF
			loInvoice = THIS.Parent.Invoices.Get(luInvoiceId)
		CATCH TO loEx
			* La factura ya esta encolada: quien reintente tiene que hacerlo con esta misma clave
			loError = loEx.UserValue
			IF NOT FacturearIsError(loError)
				loError = FacturearNewError("FacturearError", loEx.Message)
				loError.BatchId = toQueued.batchId
			ENDIF
			loError.IdempotencyKey = toQueued.idempotencyKey
			THROW loError
		ENDTRY
		RETURN loInvoice
	ENDPROC
ENDDEFINE

DEFINE CLASS FacturearWebhooks AS Custom
	PROCEDURE List
		RETURN THIS.Parent.Json("GET", "/api/webhooks")
	ENDPROC

	*-- toWebhook: url, events y headers. Necesita una clave de produccion. "secret" viene una sola vez: guardalo.
	PROCEDURE Create
		LPARAMETERS toWebhook
		RETURN THIS.Parent.Json("POST", "/api/webhooks", .NULL., FacturearNeedObject(toWebhook))
	ENDPROC

	*-- toChanges: url, events, headers, isActive
	PROCEDURE Update
		LPARAMETERS tcId, toChanges
		RETURN THIS.Parent.Json("PUT", "/api/webhooks/" + FacturearId(tcId), .NULL., FacturearNeedObject(toChanges))
	ENDPROC

	PROCEDURE Delete
		LPARAMETERS tcId
		RETURN THIS.Parent.Json("DELETE", "/api/webhooks/" + FacturearId(tcId))
	ENDPROC
ENDDEFINE

*-- Un objeto JSON: conserva los nombres como los escribis. Recibe hasta 8 pares:
*-- CREATEOBJECT("FacturearObject", "receptor", "Juan", "limit", 5)
DEFINE CLASS FacturearObject AS Custom
	nCount = 0
	DIMENSION aNames[1]
	DIMENSION aValues[1]

	PROCEDURE Init
		LPARAMETERS tcName1, tuValue1, tcName2, tuValue2, tcName3, tuValue3, tcName4, tuValue4, ;
			tcName5, tuValue5, tcName6, tuValue6, tcName7, tuValue7, tcName8, tuValue8
		LOCAL lnPair, lcPair
		FOR lnPair = 1 TO INT(PCOUNT() / 2)
			lcPair = STR(lnPair, 1)
			THIS.Set(EVALUATE("tcName" + lcPair), EVALUATE("tuValue" + lcPair))
		ENDFOR
	ENDPROC

	PROCEDURE Set
		LPARAMETERS tcName, tuValue
		LOCAL lnIndex
		lnIndex = THIS.IndexOf(tcName)
		IF lnIndex = 0
			lnIndex = THIS.nCount + 1
			DIMENSION THIS.aNames[lnIndex]
			DIMENSION THIS.aValues[lnIndex]
			THIS.nCount = lnIndex
			THIS.aNames[lnIndex] = tcName
		ENDIF
		THIS.aValues[lnIndex] = tuValue
	ENDPROC

	*-- El valor, o .NULL. si no esta
	PROCEDURE Get
		LPARAMETERS tcName
		LOCAL lnIndex
		lnIndex = THIS.IndexOf(tcName)
		RETURN IIF(lnIndex = 0, .NULL., THIS.aValues[MAX(lnIndex, 1)])
	ENDPROC

	HIDDEN PROCEDURE IndexOf
		LPARAMETERS tcName
		LOCAL lnIndex, lnFound
		lnFound = 0
		FOR lnIndex = 1 TO THIS.nCount
			IF THIS.aNames[lnIndex] == tcName
				lnFound = lnIndex
				EXIT
			ENDIF
		ENDFOR
		RETURN lnFound
	ENDPROC
ENDDEFINE

*-- Una factura para emitir. Solo impTotal es obligatorio; lo que queda en .NULL. no se manda.
*-- Para un campo que todavia no este aca: loFactura.Set("campo", valor)
DEFINE CLASS FacturearInvoice AS FacturearObject
	impTotal = .NULL.				&& total, con IVA y tributos incluidos
	cuit = .NULL.					&& CUIT emisor; si no, el CUIT por defecto de la cuenta
	cuitId = .NULL.
	description = .NULL.
	docTipo = .NULL.				&& 80 CUIT, 86 CUIL, 96 DNI, 99 consumidor final
	docNro = .NULL.
	condicionIVAReceptorId = .NULL.	&& 1 responsable inscripto, 5 consumidor final, 6 monotributo
	clientName = .NULL.
	clientAddress = .NULL.
	condicionVenta = .NULL.			&& contado, cuenta_corriente, tarjeta_debito, tarjeta_credito, transferencia, cheque, otra
	emailTo = .NULL.				&& Collection con hasta 5 mails, ver AddEmail()
	invoiceType = .NULL.			&& codigo de ARCA, ver facturear.h
	ptoVta = .NULL.
	concepto = .NULL.				&& 1 productos, 2 servicios, 3 los dos
	cbteFch = .NULL.				&& las fechas van como DATE() o como texto AAAAMMDD
	fchServDesde = .NULL.
	fchServHasta = .NULL.
	fchVtoPago = .NULL.
	monId = .NULL.					&& PES, DOL, 060 (euro)
	monCotiz = .NULL.
	export = .NULL.					&& FacturearObject con los datos de la Factura E
	impNeto = .NULL.
	impIVA = .NULL.
	impTrib = .NULL.
	impTotConc = .NULL.
	impOpEx = .NULL.
	iva = .NULL.					&& ver AddIva()
	tributos = .NULL.				&& ver AddTributo()
	opcionales = .NULL.				&& ver AddOpcional()
	compradores = .NULL.			&& ver AddComprador()
	periodoAsoc = .NULL.
	actividades = .NULL.			&& ver AddActividad()
	items = .NULL.					&& ver AddItem()
	cbtesAsoc = .NULL.				&& ver AddCbteAsoc()

	PROCEDURE Set
		LPARAMETERS tcName, tuValue
		IF PEMSTATUS(THIS, tcName, 5) AND ("," + tcName + ",") $ ("," + FacturearInvoiceFields() + ",")
			ADDPROPERTY(THIS, tcName, tuValue)
		ELSE
			DODEFAULT(tcName, tuValue)
		ENDIF
	ENDPROC

	PROCEDURE AddEmail
		LPARAMETERS tcEmail
		THIS.AddTo("emailTo", tcEmail)
	ENDPROC

	*-- Una alicuota: tnId es el codigo de ARCA (5 = 21%), ver facturear.h
	PROCEDURE AddIva
		LPARAMETERS tnId, tnBaseImp, tnImporte
		THIS.AddTo("iva", CREATEOBJECT("FacturearObject", "id", tnId, "baseImp", tnBaseImp, "importe", tnImporte))
	ENDPROC

	*-- Un renglon del detalle. tnDiscount y tnIvaRate son porcentajes; en comprobantes C, tnIvaRate va 0.
	PROCEDURE AddItem
		LPARAMETERS tcDescription, tnQuantity, tnUnitPrice, tnDiscount, tnIvaRate, tnSubtotal
		THIS.AddTo("items", CREATEOBJECT("FacturearObject", "description", tcDescription, "quantity", tnQuantity, "unitPrice", tnUnitPrice, "discount", tnDiscount, "ivaRate", tnIvaRate, "subtotal", tnSubtotal))
	ENDPROC

	*-- El comprobante que corrige una nota de credito o debito
	PROCEDURE AddCbteAsoc
		LPARAMETERS tnTipo, tnPtoVta, tnNro, tcCuit, tuCbteFch
		LOCAL loAsoc
		loAsoc = CREATEOBJECT("FacturearObject", "tipo", tnTipo, "ptoVta", tnPtoVta, "nro", tnNro)
		IF VARTYPE(tcCuit) == "C"
			loAsoc.Set("cuit", tcCuit)
		ENDIF
		IF VARTYPE(tuCbteFch) $ "CDT"
			loAsoc.Set("cbteFch", tuCbteFch)
		ENDIF
		THIS.AddTo("cbtesAsoc", loAsoc)
	ENDPROC

	PROCEDURE AddTributo
		LPARAMETERS tnId, tcDesc, tnBaseImp, tnAlic, tnImporte
		THIS.AddTo("tributos", CREATEOBJECT("FacturearObject", "id", tnId, "desc", tcDesc, "baseImp", tnBaseImp, "alic", tnAlic, "importe", tnImporte))
	ENDPROC

	PROCEDURE AddOpcional
		LPARAMETERS tcId, tcValor
		THIS.AddTo("opcionales", CREATEOBJECT("FacturearObject", "id", tcId, "valor", tcValor))
	ENDPROC

	PROCEDURE AddComprador
		LPARAMETERS tnDocTipo, tnDocNro, tnPorcentaje
		THIS.AddTo("compradores", CREATEOBJECT("FacturearObject", "docTipo", tnDocTipo, "docNro", tnDocNro, "porcentaje", tnPorcentaje))
	ENDPROC

	PROCEDURE AddActividad
		LPARAMETERS tnId
		THIS.AddTo("actividades", CREATEOBJECT("FacturearObject", "id", tnId))
	ENDPROC

	HIDDEN PROCEDURE AddTo
		LPARAMETERS tcField, tuValue
		LOCAL loList
		loList = GETPEM(THIS, tcField)
		IF NOT FacturearIsList(loList)
			loList = CREATEOBJECT("Collection")
			ADDPROPERTY(THIS, tcField, loList)
		ENDIF
		loList.Add(tuValue)
	ENDPROC
ENDDEFINE

*-- El error de todas las operaciones. En CATCH TO loEx, es loEx.UserValue.
DEFINE CLASS FacturearError AS Exception
	Kind = "FacturearError"		&& ApiError, ConnectionError, InvoiceRejectedError, BatchTimeoutError, WebhookSignatureError
	IdempotencyKey = ""			&& reintenta con esta misma clave: con otra saldria una segunda factura
	Status = 0					&& ApiError: el estado HTTP
	Code = ""					&& ApiError: codigo estable, usalo para decidir que hacer
	Resolution = ""				&& ApiError: que conviene hacer, en palabras de la API
	Body = .NULL.				&& ApiError: la respuesta entera; los errores de validacion estan en Body.details
	BatchId = ""				&& InvoiceRejectedError y BatchTimeoutError
	Messages = .NULL.			&& InvoiceRejectedError: Collection con los motivos
	Item = .NULL.				&& InvoiceRejectedError: el item del lote
	Cause = ""					&& ConnectionError: que dijo Windows
ENDDEFINE

*-- Lector de JSON. Los objetos salen como Empty y las listas como Collection.
DEFINE CLASS FacturearParser AS Custom
	HIDDEN cText, nPos, nLen
	cText = ""
	nPos = 1
	nLen = 0

	PROCEDURE Parse
		LPARAMETERS tcText
		LOCAL luValue
		THIS.cText = tcText
		THIS.nLen = LEN(tcText)
		THIS.nPos = 1
		luValue = THIS.ReadValue()
		IF THIS.NextChar() == ""
			RETURN luValue
		ENDIF
		ERROR "JSON"
	ENDPROC

	*-- Saltea los blancos y devuelve el caracter que sigue, o "" al final
	HIDDEN PROCEDURE NextChar
		LOCAL lcChar
		lcChar = SUBSTR(THIS.cText, THIS.nPos, 1)
		DO WHILE LEN(lcChar) = 1 AND lcChar $ (" " + CHR(9) + CHR(10) + CHR(13))
			THIS.nPos = THIS.nPos + 1
			lcChar = SUBSTR(THIS.cText, THIS.nPos, 1)
		ENDDO
		RETURN lcChar
	ENDPROC

	HIDDEN PROCEDURE ReadValue
		LOCAL lcChar
		lcChar = THIS.NextChar()
		DO CASE
		CASE lcChar == "{"
			RETURN THIS.ReadObject()
		CASE lcChar == "["
			RETURN THIS.ReadList()
		CASE lcChar == ["]
			RETURN THIS.ReadString()
		CASE SUBSTR(THIS.cText, THIS.nPos, 4) == "true"
			THIS.nPos = THIS.nPos + 4
			RETURN .T.
		CASE SUBSTR(THIS.cText, THIS.nPos, 5) == "false"
			THIS.nPos = THIS.nPos + 5
			RETURN .F.
		CASE SUBSTR(THIS.cText, THIS.nPos, 4) == "null"
			THIS.nPos = THIS.nPos + 4
			RETURN .NULL.
		ENDCASE
		RETURN THIS.ReadNumber()
	ENDPROC

	HIDDEN PROCEDURE ReadObject
		LOCAL loObject, lcChar, lcName, luValue
		loObject = CREATEOBJECT("Empty")
		THIS.nPos = THIS.nPos + 1
		IF THIS.NextChar() == "}"
			THIS.nPos = THIS.nPos + 1
			RETURN loObject
		ENDIF
		DO WHILE .T.
			IF NOT THIS.NextChar() == ["]
				ERROR "JSON"
			ENDIF
			lcName = THIS.ReadString()
			IF NOT THIS.NextChar() == ":"
				ERROR "JSON"
			ENDIF
			THIS.nPos = THIS.nPos + 1
			luValue = THIS.ReadValue()
			ADDPROPERTY(loObject, FacturearPropertyName(lcName), luValue)
			lcChar = THIS.NextChar()
			THIS.nPos = THIS.nPos + 1
			IF lcChar == "}"
				EXIT
			ENDIF
			IF NOT lcChar == ","
				ERROR "JSON"
			ENDIF
		ENDDO
		RETURN loObject
	ENDPROC

	HIDDEN PROCEDURE ReadList
		LOCAL loList, lcChar, luValue
		loList = CREATEOBJECT("Collection")
		THIS.nPos = THIS.nPos + 1
		IF THIS.NextChar() == "]"
			THIS.nPos = THIS.nPos + 1
			RETURN loList
		ENDIF
		DO WHILE .T.
			luValue = THIS.ReadValue()
			loList.Add(luValue)
			lcChar = THIS.NextChar()
			THIS.nPos = THIS.nPos + 1
			IF lcChar == "]"
				EXIT
			ENDIF
			IF NOT lcChar == ","
				ERROR "JSON"
			ENDIF
		ENDDO
		RETURN loList
	ENDPROC

	HIDDEN PROCEDURE ReadString
		LOCAL lcResult, lcChunk, lnQuote, lnSlash, lcEscape
		lcResult = ""
		THIS.nPos = THIS.nPos + 1
		DO WHILE .T.
			IF THIS.nPos > THIS.nLen
				ERROR "JSON"
			ENDIF
			lcChunk = SUBSTR(THIS.cText, THIS.nPos, 512)
			lnQuote = AT(["], lcChunk)
			lnSlash = AT("\", lcChunk)
			DO CASE
			CASE lnSlash > 0 AND (lnQuote = 0 OR lnSlash < lnQuote)
				lcResult = lcResult + LEFT(lcChunk, lnSlash - 1)
				lcEscape = SUBSTR(THIS.cText, THIS.nPos + lnSlash, 1)
				THIS.nPos = THIS.nPos + lnSlash + 1
				DO CASE
				CASE LEN(lcEscape) = 1 AND lcEscape $ ["\/]
					lcResult = lcResult + lcEscape
				CASE lcEscape == "n"
					lcResult = lcResult + CHR(10)
				CASE lcEscape == "r"
					lcResult = lcResult + CHR(13)
				CASE lcEscape == "t"
					lcResult = lcResult + CHR(9)
				CASE lcEscape == "b"
					lcResult = lcResult + CHR(8)
				CASE lcEscape == "f"
					lcResult = lcResult + CHR(12)
				CASE lcEscape == "u"
					lcResult = lcResult + THIS.ReadUnicode()
				OTHERWISE
					ERROR "JSON"
				ENDCASE
			CASE lnQuote > 0
				lcResult = lcResult + LEFT(lcChunk, lnQuote - 1)
				THIS.nPos = THIS.nPos + lnQuote
				EXIT
			OTHERWISE
				lcResult = lcResult + lcChunk
				THIS.nPos = THIS.nPos + LEN(lcChunk)
			ENDCASE
		ENDDO
		RETURN lcResult
	ENDPROC

	*-- \uXXXX en la pagina de codigos de Windows; lo que no existe ahi sale como "?"
	HIDDEN PROCEDURE ReadUnicode
		LOCAL lnCode, lcAnsi
		lnCode = THIS.ReadHex(THIS.nPos)
		THIS.nPos = THIS.nPos + 4
		IF lnCode < 128
			RETURN CHR(lnCode)
		ENDIF
		IF BETWEEN(lnCode, 0xD800, 0xDFFF)
			IF lnCode < 0xDC00 AND SUBSTR(THIS.cText, THIS.nPos, 2) == "\u" AND BETWEEN(THIS.ReadHex(THIS.nPos + 2), 0xDC00, 0xDFFF)
				THIS.nPos = THIS.nPos + 6
			ENDIF
			RETURN "?"
		ENDIF
		lcAnsi = STRCONV(CHR(MOD(lnCode, 256)) + CHR(INT(lnCode / 256)), 6)
		RETURN IIF(LEN(lcAnsi) = 0, "?", lcAnsi)
	ENDPROC

	HIDDEN PROCEDURE ReadHex
		LPARAMETERS tnPos
		LOCAL lcHex, lnIndex, lnCode
		lcHex = UPPER(SUBSTR(THIS.cText, tnPos, 4))
		IF LEN(lcHex) < 4 OR NOT CHRTRAN(lcHex, "0123456789ABCDEF", "") == ""
			ERROR "JSON"
		ENDIF
		lnCode = 0
		FOR lnIndex = 1 TO 4
			lnCode = lnCode * 16 + AT(SUBSTR(lcHex, lnIndex, 1), "0123456789ABCDEF") - 1
		ENDFOR
		RETURN lnCode
	ENDPROC

	*-- Sin VAL() con decimales: depende de SET POINT
	HIDDEN PROCEDURE ReadNumber
		LOCAL lnSign, lcInt, lcFrac, lcExp, lnExpSign, lnValue, lnPower
		lnSign = IIF(SUBSTR(THIS.cText, THIS.nPos, 1) == "-", -1, 1)
		THIS.nPos = THIS.nPos + IIF(lnSign < 0, 1, 0)
		lcInt = THIS.ReadDigits()
		lcFrac = ""
		IF SUBSTR(THIS.cText, THIS.nPos, 1) == "."
			THIS.nPos = THIS.nPos + 1
			lcFrac = THIS.ReadDigits()
		ENDIF
		lnPower = -LEN(lcFrac)
		IF LOWER(SUBSTR(THIS.cText, THIS.nPos, 1)) == "e"
			THIS.nPos = THIS.nPos + 1
			lnExpSign = IIF(SUBSTR(THIS.cText, THIS.nPos, 1) == "-", -1, 1)
			IF LEN(SUBSTR(THIS.cText, THIS.nPos, 1)) = 1 AND SUBSTR(THIS.cText, THIS.nPos, 1) $ "+-"
				THIS.nPos = THIS.nPos + 1
			ENDIF
			lcExp = THIS.ReadDigits()
			lnPower = lnPower + lnExpSign * VAL(lcExp)
		ENDIF
		lnValue = VAL(lcInt + lcFrac)
		lnValue = IIF(lnPower < 0, lnValue / 10 ^ (-lnPower), lnValue * 10 ^ lnPower)
		RETURN lnSign * lnValue
	ENDPROC

	HIDDEN PROCEDURE ReadDigits
		LOCAL lcDigits, lcChar
		lcDigits = ""
		lcChar = SUBSTR(THIS.cText, THIS.nPos, 1)
		DO WHILE LEN(lcChar) = 1 AND lcChar $ "0123456789"
			lcDigits = lcDigits + lcChar
			THIS.nPos = THIS.nPos + 1
			lcChar = SUBSTR(THIS.cText, THIS.nPos, 1)
		ENDDO
		IF lcDigits == ""
			ERROR "JSON"
		ENDIF
		RETURN lcDigits
	ENDPROC
ENDDEFINE

*-- El CAE y su vencimiento (AAAAMMDD) en .cae y .expiresAt, o .NULL. si ARCA no la autorizo
FUNCTION FacturearCaeOf
	LPARAMETERS toInvoice
	LOCAL luDetail, lcCae, loCae
	luDetail = FacturearValue(toInvoice, "feCabResp.FeDetResp.FECAEDetResponse")
	IF FacturearIsList(luDetail)
		luDetail = IIF(luDetail.Count = 0, .NULL., luDetail.Item(1))
	ENDIF
	lcCae = FacturearText(FacturearValue(luDetail, "CAE"))
	IF EMPTY(lcCae)
		RETURN .NULL.
	ENDIF
	loCae = CREATEOBJECT("Empty")
	ADDPROPERTY(loCae, "cae", lcCae)
	ADDPROPERTY(loCae, "expiresAt", FacturearText(FacturearValue(luDetail, "CAEFchVto")))
	RETURN loCae
ENDFUNC

*-- Por que fallo un item de un lote: una Collection de textos
FUNCTION FacturearErrorMessagesOf
	LPARAMETERS toItem
	LOCAL luReason, loMessages, lnIndex, luEntry
	loMessages = CREATEOBJECT("Collection")
	luReason = FacturearValue(toItem, "responseBody.errorMessages")
	IF FacturearIsList(luReason)
		FOR lnIndex = 1 TO luReason.Count
			luEntry = luReason.Item(lnIndex)
			loMessages.Add(FacturearDescribe(luEntry))
		ENDFOR
	ENDIF
	IF loMessages.Count = 0 AND NOT EMPTY(FacturearText(luReason))
		loMessages.Add(FacturearText(luReason))
	ENDIF
	IF loMessages.Count = 0
		luReason = FacturearText(FacturearValue(toItem, "responseBody.error"))
		IF NOT EMPTY(luReason)
			loMessages.Add(luReason)
		ENDIF
	ENDIF
	RETURN loMessages
ENDFUNC

*-- Verifica el header Facturear-Signature y devuelve el aviso. tcRawBody son los bytes tal como llegaron.
*-- tnToleranceSeconds: antiguedad maxima, 300 por defecto; 0 la ignora.
FUNCTION FacturearVerifyWebhook
	LPARAMETERS tcRawBody, tcSignature, tcSecret, tnToleranceSeconds, tnNow
	LOCAL laParts[1], lnIndex, lcPart, lcValue, lcTimestamp, lcExpected, lnReceived, llMatches, lnTolerance, lnNow, loPayload
	IF NOT VARTYPE(tcSecret) == "C" OR EMPTY(tcSecret)
		THROW FacturearNewError("WebhookSignatureError", "Falta el secreto de firma (whsec_...)")
	ENDIF
	lcTimestamp = ""
	lnReceived = 0
	IF VARTYPE(tcSignature) == "C"
		FOR lnIndex = 1 TO ALINES(laParts, tcSignature, 1 + 4, ",")
			lcPart = laParts[lnIndex]
			lcValue = SUBSTR(lcPart, AT("=", lcPart) + 1)
			IF LEFT(lcPart, 2) == "t=" AND BETWEEN(LEN(lcValue), 1, 12) AND CHRTRAN(lcValue, "0123456789", "") == ""
				lcTimestamp = lcValue
			ENDIF
			IF LEFT(lcPart, 3) == "v1=" AND LEN(lcValue) > 0
				lnReceived = lnReceived + 1
			ENDIF
		ENDFOR
	ENDIF
	IF lcTimestamp == "" OR lnReceived = 0
		THROW FacturearNewError("WebhookSignatureError", "El header Facturear-Signature falta o est" + A_ACUTE + " mal formado")
	ENDIF

	lcExpected = FacturearHmacSha256(tcSecret, lcTimestamp + "." + tcRawBody)
	llMatches = .F.
	FOR lnIndex = 1 TO ALEN(laParts)
		IF LEFT(laParts[lnIndex], 3) == "v1=" AND FacturearSameText(LOWER(SUBSTR(laParts[lnIndex], 4)), lcExpected)
			llMatches = .T.
		ENDIF
	ENDFOR
	IF NOT llMatches
		THROW FacturearNewError("WebhookSignatureError", "La firma no coincide")
	ENDIF

	lnTolerance = IIF(VARTYPE(tnToleranceSeconds) == "N", tnToleranceSeconds, 300)
	lnNow = IIF(VARTYPE(tnNow) == "N", tnNow, FacturearUnixTime())
	IF lnTolerance > 0 AND ABS(lnNow - VAL(lcTimestamp)) > lnTolerance
		THROW FacturearNewError("WebhookSignatureError", "El aviso es demasiado viejo")
	ENDIF
	loPayload = FacturearTryParse(tcRawBody)
	IF ISNULL(loPayload)
		THROW FacturearNewError("FacturearError", "El aviso no es JSON")
	ENDIF
	RETURN loPayload
ENDFUNC

*-- Lee un campo sin fallar si no esta: FacturearValue(loFactura, "feCabResp.FeCabResp.PtoVta", 0)
FUNCTION FacturearValue
	LPARAMETERS toObject, tcPath, tuDefault
	LOCAL laNames[1], lnIndex, luValue, luDefault
	luDefault = IIF(PCOUNT() < 3, .NULL., tuDefault)
	luValue = toObject
	FOR lnIndex = 1 TO ALINES(laNames, tcPath, 1, ".")
		IF NOT VARTYPE(luValue) == "O" OR NOT PEMSTATUS(luValue, laNames[lnIndex], 5)
			RETURN luDefault
		ENDIF
		luValue = GETPEM(luValue, laNames[lnIndex])
	ENDFOR
	RETURN luValue
ENDFUNC

*-- El JSON de un objeto, una Collection o un valor, en UTF-8
FUNCTION FacturearJson
	LPARAMETERS tuValue
	RETURN STRCONV(FacturearEncode(tuValue), 9)
ENDFUNC

FUNCTION FacturearEncode
	LPARAMETERS tuValue
	LOCAL lcType, lcJson, lnIndex, lnCount, laNames[1], laValues[1]
	lcType = VARTYPE(tuValue)
	DO CASE
	CASE lcType == "X"
		RETURN "null"
	CASE lcType == "L"
		RETURN IIF(tuValue, "true", "false")
	CASE lcType $ "NY"
		RETURN FacturearNumber(tuValue)
	CASE lcType $ "DT"
		RETURN IIF(EMPTY(tuValue), "null", ["] + DTOS(tuValue) + ["])
	CASE lcType == "C"
		RETURN ["] + FacturearEscape(tuValue) + ["]
	CASE NOT lcType == "O"
		THROW FacturearNewError("FacturearError", "Hay un valor que no se puede mandar como JSON")
	ENDCASE

	lcJson = ""
	IF FacturearIsList(tuValue)
		FOR lnIndex = 1 TO tuValue.Count
			lcJson = lcJson + IIF(lnIndex = 1, "", ",") + FacturearEncode(tuValue.Item(lnIndex))
		ENDFOR
		RETURN "[" + lcJson + "]"
	ENDIF
	lnCount = FacturearFields(tuValue, @laNames, @laValues)
	FOR lnIndex = 1 TO lnCount
		lcJson = lcJson + IIF(lnIndex = 1, "", ",") + ["] + FacturearEscape(laNames[lnIndex]) + [":] + FacturearEncode(laValues[lnIndex])
	ENDFOR
	RETURN "{" + lcJson + "}"
ENDFUNC

*-- Los campos de un objeto para mandar, con su nombre exacto. Devuelve cuantos son.
FUNCTION FacturearFields
	LPARAMETERS toObject, taNames, taValues
	LOCAL lnCount, lnIndex, lnFields, laFields[1], lcName, luValue
	lnCount = 0
	DO CASE
	CASE PEMSTATUS(toObject, "aNames", 5) AND PEMSTATUS(toObject, "nCount", 5)
		IF PEMSTATUS(toObject, "impTotal", 5)
			FOR lnIndex = 1 TO ALINES(laFields, FacturearInvoiceFields(), 1, ",")
				luValue = GETPEM(toObject, laFields[lnIndex])
				IF NOT ISNULL(luValue)
					lnCount = lnCount + 1
					DIMENSION taNames[lnCount], taValues[lnCount]
					taNames[lnCount] = laFields[lnIndex]
					taValues[lnCount] = luValue
				ENDIF
			ENDFOR
		ENDIF
		FOR lnIndex = 1 TO toObject.nCount
			lnCount = lnCount + 1
			DIMENSION taNames[lnCount], taValues[lnCount]
			taNames[lnCount] = toObject.aNames[lnIndex]
			taValues[lnCount] = toObject.aValues[lnIndex]
		ENDFOR
	CASE LOWER(FacturearText(FacturearBaseClass(toObject))) == "empty"
		* Un objeto comun o de SCATTER NAME: VFP guarda los nombres en mayusculas y rellena los textos
		lnFields = AMEMBERS(laFields, toObject)
		FOR lnIndex = 1 TO lnFields
			luValue = GETPEM(toObject, laFields[lnIndex])
			IF ISNULL(luValue) OR (VARTYPE(luValue) $ "DT" AND EMPTY(luValue))
				LOOP
			ENDIF
			lcName = FacturearFieldName(laFields[lnIndex])
			IF EMPTY(lcName)
				THROW FacturearNewError("FacturearError", "La API no tiene un campo " + laFields[lnIndex] + ". Si es nuevo, us" + A_ACUTE + " un FacturearObject.")
			ENDIF
			lnCount = lnCount + 1
			DIMENSION taNames[lnCount], taValues[lnCount]
			taNames[lnCount] = lcName
			taValues[lnCount] = IIF(VARTYPE(luValue) == "C", RTRIM(luValue), luValue)
		ENDFOR
	OTHERWISE
		THROW FacturearNewError("FacturearError", "Solo se pueden mandar FacturearInvoice, FacturearObject, Collection y objetos Empty o de SCATTER NAME")
	ENDCASE
	RETURN lnCount
ENDFUNC

FUNCTION FacturearInvoiceFields
	RETURN "impTotal,cuit,cuitId,description,docTipo,docNro,condicionIVAReceptorId,clientName,clientAddress,condicionVenta,emailTo," + ;
		"invoiceType,ptoVta,concepto,cbteFch,fchServDesde,fchServHasta,fchVtoPago,monId,monCotiz,export,impNeto,impIVA,impTrib," + ;
		"impTotConc,impOpEx,iva,tributos,opcionales,compradores,periodoAsoc,actividades,items,cbtesAsoc"
ENDFUNC

*-- El nombre de un campo de la API con sus mayusculas, o "" si no existe
FUNCTION FacturearFieldName
	LPARAMETERS tcName
	LOCAL lcFields, lnPos
	lcFields = "," + FacturearInvoiceFields() + ;
		",id,baseImp,importe,desc,alic,valor,porcentaje,fchDesde,fchHasta,quantity,unitPrice,discount,ivaRate,subtotal,tipo,nro," + ;
		"kind,country,countryCuit,taxId,language,paymentDate,paymentTerms,incoterms,incotermsDetail,permit,paidInSameCurrency,commercialNotes," + ;
		"page,limit,status,comprobante,receptor,search,url,events,headers,isActive,"
	lnPos = ATC("," + tcName + ",", lcFields)
	RETURN IIF(lnPos = 0, "", SUBSTR(lcFields, lnPos + 1, LEN(tcName)))
ENDFUNC

FUNCTION FacturearEscape
	LPARAMETERS tcText
	LOCAL lcText, lnCode
	lcText = STRTRAN(tcText, "\", "\\")
	lcText = STRTRAN(lcText, ["], [\"])
	lcText = STRTRAN(lcText, CHR(13), "\r")
	lcText = STRTRAN(lcText, CHR(10), "\n")
	lcText = STRTRAN(lcText, CHR(9), "\t")
	FOR lnCode = 0 TO 31
		IF CHR(lnCode) $ lcText
			lcText = STRTRAN(lcText, CHR(lnCode), "\u00" + RIGHT(TRANSFORM(lnCode, "@0"), 2))
		ENDIF
	ENDFOR
	RETURN lcText
ENDFUNC

*-- Un numero con punto decimal, sin exponente y hasta 6 decimales, sin depender de SET POINT ni SET DECIMALS
FUNCTION FacturearNumber
	LPARAMETERS tnValue
	LOCAL lnValue, lcNumber
	lnValue = IIF(VARTYPE(tnValue) == "Y", MTON(tnValue), tnValue)
	lcNumber = CHRTRAN(ALLTRIM(STR(lnValue, 24, 6)), SET("POINT"), ".")
	IF "*" $ lcNumber OR "E" $ UPPER(lcNumber)
		THROW FacturearNewError("FacturearError", "Hay un n" + CHR(250) + "mero demasiado grande para mandar")
	ENDIF
	lcNumber = RTRIM(RTRIM(lcNumber, 0, "0"), 0, ".")
	RETURN IIF(lcNumber == "" OR lcNumber == "-" OR lcNumber == "-0", "0", lcNumber)
ENDFUNC

*-- Un texto a partir de cualquier valor simple; "" para .NULL. y objetos
FUNCTION FacturearText
	LPARAMETERS tuValue
	DO CASE
	CASE VARTYPE(tuValue) == "C"
		RETURN tuValue
	CASE VARTYPE(tuValue) $ "NY"
		RETURN FacturearNumber(tuValue)
	ENDCASE
	RETURN ""
ENDFUNC

*-- El objeto o la lista de un JSON en UTF-8, o .NULL. si no lo es
FUNCTION FacturearTryParse
	LPARAMETERS tcData
	LOCAL luValue, loEx, loParser
	luValue = .NULL.
	TRY
		loParser = CREATEOBJECT("FacturearParser")
		luValue = loParser.Parse(STRCONV(tcData, 11))
	CATCH TO loEx
		luValue = .NULL.
	ENDTRY
	RETURN IIF(VARTYPE(luValue) == "O", luValue, .NULL.)
ENDFUNC

*-- Un texto legible de cualquier valor de una respuesta: "code: 10016, msg: ..."
FUNCTION FacturearDescribe
	LPARAMETERS tuValue
	LOCAL laNames[1], lnIndex, lcText
	IF NOT VARTYPE(tuValue) == "O"
		RETURN FacturearText(tuValue)
	ENDIF
	lcText = ""
	IF FacturearIsList(tuValue)
		FOR lnIndex = 1 TO tuValue.Count
			lcText = lcText + IIF(lnIndex = 1, "", "; ") + FacturearDescribe(tuValue.Item(lnIndex))
		ENDFOR
	ELSE
		FOR lnIndex = 1 TO AMEMBERS(laNames, tuValue)
			lcText = lcText + IIF(lnIndex = 1, "", ", ") + LOWER(laNames[lnIndex]) + ": " + FacturearDescribe(GETPEM(tuValue, laNames[lnIndex]))
		ENDFOR
	ENDIF
	RETURN lcText
ENDFUNC

FUNCTION FacturearQuery
	LPARAMETERS toQuery
	LOCAL lcQuery, lnIndex, laNames[1], laValues[1], luValue
	lcQuery = ""
	IF VARTYPE(toQuery) == "O"
		FOR lnIndex = 1 TO FacturearFields(toQuery, @laNames, @laValues)
			luValue = laValues[lnIndex]
			IF NOT ISNULL(luValue)
				luValue = IIF(VARTYPE(luValue) == "L", IIF(luValue, "true", "false"), FacturearText(luValue))
				lcQuery = lcQuery + IIF(lcQuery == "", "?", "&") + FacturearUrlEncode(laNames[lnIndex]) + "=" + FacturearUrlEncode(luValue)
			ENDIF
		ENDFOR
	ENDIF
	RETURN lcQuery
ENDFUNC

FUNCTION FacturearUrlEncode
	LPARAMETERS tcText
	LOCAL lcUtf8, lcResult, lnIndex, lcChar
	lcUtf8 = STRCONV(tcText, 9)
	lcResult = ""
	FOR lnIndex = 1 TO LEN(lcUtf8)
		lcChar = SUBSTR(lcUtf8, lnIndex, 1)
		IF lcChar $ "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~"
			lcResult = lcResult + lcChar
		ELSE
			lcResult = lcResult + "%" + RIGHT(TRANSFORM(ASC(lcChar), "@0"), 2)
		ENDIF
	ENDFOR
	RETURN lcResult
ENDFUNC

*-- Un id para la URL. Vacio es un error: sin el, el pedido iria a otra operacion.
FUNCTION FacturearId
	LPARAMETERS tcId
	IF NOT VARTYPE(tcId) == "C" OR EMPTY(tcId)
		THROW FacturearNewError("FacturearError", "Falta el id")
	ENDIF
	RETURN FacturearUrlEncode(ALLTRIM(tcId))
ENDFUNC

FUNCTION FacturearNeedObject
	LPARAMETERS toValue, tlList
	IF NOT VARTYPE(toValue) == "O" OR NOT (FacturearIsList(toValue) == tlList)
		THROW FacturearNewError("FacturearError", IIF(tlList, "Las facturas del lote van en una Collection", "Faltan los datos"))
	ENDIF
	RETURN toValue
ENDFUNC

FUNCTION FacturearBaseClass
	LPARAMETERS toObject
	RETURN IIF(PEMSTATUS(toObject, "BaseClass", 5), toObject.BaseClass, "Empty")
ENDFUNC

FUNCTION FacturearIsList
	LPARAMETERS tuValue
	RETURN VARTYPE(tuValue) == "O" AND LOWER(FacturearText(FacturearBaseClass(tuValue))) == "collection"
ENDFUNC

FUNCTION FacturearIsError
	LPARAMETERS tuValue
	RETURN VARTYPE(tuValue) == "O" AND PEMSTATUS(tuValue, "IdempotencyKey", 5) AND PEMSTATUS(tuValue, "Kind", 5)
ENDFUNC

FUNCTION FacturearNewError
	LPARAMETERS tcKind, tcMessage, tcIdempotencyKey
	LOCAL loError
	loError = CREATEOBJECT("FacturearError")
	loError.Kind = tcKind
	loError.Message = tcMessage
	loError.IdempotencyKey = IIF(VARTYPE(tcIdempotencyKey) == "C", tcIdempotencyKey, "")
	RETURN loError
ENDFUNC

FUNCTION FacturearJoin
	LPARAMETERS toList, tcDefault
	LOCAL lcText, lnIndex
	lcText = ""
	FOR lnIndex = 1 TO toList.Count
		lcText = lcText + IIF(lnIndex = 1, "", "; ") + toList.Item(lnIndex)
	ENDFOR
	RETURN IIF(EMPTY(lcText), tcDefault, lcText)
ENDFUNC

FUNCTION FacturearHeader
	LPARAMETERS tcHeaders, tcName
	RETURN STREXTRACT(CHR(10) + tcHeaders + CHR(13), CHR(10) + tcName + ":", CHR(13), 1, 1)
ENDFUNC

FUNCTION FacturearPropertyName
	LPARAMETERS tcName
	LOCAL lcName
	lcName = CHRTRAN(tcName, CHRTRAN(tcName, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_", ""), REPLICATE("_", LEN(tcName)))
	RETURN IIF(LEN(lcName) = 0 OR LEFT(lcName, 1) $ "0123456789", "_", "") + LEFT(lcName, 200)
ENDFUNC

FUNCTION FacturearIsPrintable
	LPARAMETERS tcText
	LOCAL lnIndex, llPrintable
	llPrintable = .T.
	FOR lnIndex = 1 TO LEN(tcText)
		llPrintable = llPrintable AND BETWEEN(ASC(SUBSTR(tcText, lnIndex, 1)), 32, 126)
	ENDFOR
	RETURN llPrintable
ENDFUNC

*-- Compara siempre todo el texto, para no dar pistas con el tiempo de respuesta
FUNCTION FacturearSameText
	LPARAMETERS tcReceived, tcExpected
	LOCAL lnIndex, lnDiff
	IF NOT LEN(tcReceived) = LEN(tcExpected)
		RETURN .F.
	ENDIF
	lnDiff = 0
	FOR lnIndex = 1 TO LEN(tcExpected)
		lnDiff = BITOR(lnDiff, BITXOR(ASC(SUBSTR(tcReceived, lnIndex, 1)), ASC(SUBSTR(tcExpected, lnIndex, 1))))
	ENDFOR
	RETURN lnDiff = 0
ENDFUNC

*-- Espera sin procesar eventos: asi un segundo clic no emite otra factura mientras tanto
FUNCTION FacturearPause
	LPARAMETERS tnSeconds
	DECLARE Sleep IN kernel32 AS FacturearSleep INTEGER
	FacturearSleep(INT(tnSeconds * 1000))
ENDFUNC

FUNCTION FacturearUuid
	LOCAL lcGuid, lcHex
	DECLARE INTEGER CoCreateGuid IN ole32 AS FacturearCreateGuid STRING @
	lcGuid = REPLICATE(CHR(0), 16)
	IF NOT FacturearCreateGuid(@lcGuid) = 0
		THROW FacturearNewError("FacturearError", "Windows no pudo generar la clave de idempotencia. Pas" + A_ACUTE + " una propia.")
	ENDIF
	* Los tres primeros grupos vienen con los bytes al reves
	lcHex = LOWER(STRCONV(SUBSTR(lcGuid, 4, 1) + SUBSTR(lcGuid, 3, 1) + SUBSTR(lcGuid, 2, 1) + SUBSTR(lcGuid, 1, 1) + ;
		SUBSTR(lcGuid, 6, 1) + SUBSTR(lcGuid, 5, 1) + SUBSTR(lcGuid, 8, 1) + SUBSTR(lcGuid, 7, 1) + SUBSTR(lcGuid, 9), 15))
	RETURN LEFT(lcHex, 8) + "-" + SUBSTR(lcHex, 9, 4) + "-" + SUBSTR(lcHex, 13, 4) + "-" + SUBSTR(lcHex, 17, 4) + "-" + SUBSTR(lcHex, 21)
ENDFUNC

*-- Segundos desde 1970, en hora universal
FUNCTION FacturearUnixTime
	LOCAL lcTime, lnIndex, lnTicks
	DECLARE GetSystemTimeAsFileTime IN kernel32 AS FacturearFileTime STRING @
	lcTime = REPLICATE(CHR(0), 8)
	FacturearFileTime(@lcTime)
	lnTicks = 0
	FOR lnIndex = 8 TO 1 STEP -1
		lnTicks = lnTicks * 256 + ASC(SUBSTR(lcTime, lnIndex, 1))
	ENDFOR
	RETURN INT(lnTicks / 10000000 - 11644473600)
ENDFUNC

*-- HMAC-SHA256 en hexadecimal, con la criptografia de Windows
FUNCTION FacturearHmacSha256
	LPARAMETERS tcSecret, tcData
	LOCAL lnAlgorithm, lnHash, lcHash, llOk
	DECLARE INTEGER BCryptOpenAlgorithmProvider IN bcrypt AS FacturearBcOpen INTEGER @, STRING, INTEGER, INTEGER
	DECLARE INTEGER BCryptCreateHash IN bcrypt AS FacturearBcCreate INTEGER, INTEGER @, INTEGER, INTEGER, STRING, INTEGER, INTEGER
	DECLARE INTEGER BCryptHashData IN bcrypt AS FacturearBcData INTEGER, STRING, INTEGER, INTEGER
	DECLARE INTEGER BCryptFinishHash IN bcrypt AS FacturearBcFinish INTEGER, STRING @, INTEGER, INTEGER
	DECLARE INTEGER BCryptDestroyHash IN bcrypt AS FacturearBcDestroy INTEGER
	DECLARE INTEGER BCryptCloseAlgorithmProvider IN bcrypt AS FacturearBcClose INTEGER, INTEGER
	STORE 0 TO lnAlgorithm, lnHash
	lcHash = REPLICATE(CHR(0), 32)
	llOk = FacturearBcOpen(@lnAlgorithm, STRCONV("SHA256" + CHR(0), 5), 0, 8) = 0	&& 8: HMAC
	IF llOk
		llOk = FacturearBcCreate(lnAlgorithm, @lnHash, 0, 0, tcSecret, LEN(tcSecret), 0) = 0
		IF llOk
			llOk = FacturearBcData(lnHash, tcData, LEN(tcData), 0) = 0 AND FacturearBcFinish(lnHash, @lcHash, 32, 0) = 0
			FacturearBcDestroy(lnHash)
		ENDIF
		FacturearBcClose(lnAlgorithm, 0)
	ENDIF
	IF NOT llOk
		THROW FacturearNewError("FacturearError", "Windows no pudo calcular la firma")
	ENDIF
	RETURN LOWER(STRCONV(lcHash, 15))
ENDFUNC
