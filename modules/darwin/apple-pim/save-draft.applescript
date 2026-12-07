on jsonEscape(rawText)
	set t to rawText as text
	set t to my replaceText(t, "\\", "\\\\")
	set t to my replaceText(t, "\"", "\\\"")
	set t to my replaceText(t, return, "\\n")
	set t to my replaceText(t, linefeed, "\\n")
	set t to my replaceText(t, tab, "\\t")
	return "\"" & t & "\""
end jsonEscape

on replaceText(sourceText, findText, replacementText)
	set prevTIDs to AppleScript's text item delimiters
	set AppleScript's text item delimiters to findText
	set parts to text items of sourceText
	set AppleScript's text item delimiters to replacementText
	set resultText to parts as text
	set AppleScript's text item delimiters to prevTIDs
	return resultText
end replaceText

on jsonStringArray(itemsList)
	set encodedItems to {}
	repeat with anItem in itemsList
		set end of encodedItems to my jsonEscape(anItem as text)
	end repeat
	set prevTIDs to AppleScript's text item delimiters
	set AppleScript's text item delimiters to ","
	set joined to encodedItems as text
	set AppleScript's text item delimiters to prevTIDs
	return "[" & joined & "]"
end jsonStringArray

on findMessageByRfcId(targetBareId, targetBracketId, mboxList)
	tell application "Mail"
		repeat with mb in mboxList
			try
				set matches to (messages of mb whose message id is targetBareId or message id is targetBracketId)
				if (count of matches) > 0 then
					return item 1 of matches
				end if
			end try
		end repeat
		repeat with mb in mboxList
			try
				set subMboxes to mailboxes of mb
				if (count of subMboxes) > 0 then
					set foundMsg to my findMessageByRfcId(targetBareId, targetBracketId, subMboxes)
					if foundMsg is not missing value then return foundMsg
				end if
			end try
		end repeat
	end tell
	return missing value
end findMessageByRfcId

on resolveFromAddress(fromInput)
	if fromInput is "" then return ""
	if fromInput contains "@" then return fromInput
	tell application "Mail"
		try
			set acct to (first account whose name is fromInput)
			set addrs to email addresses of acct
			if (count of addrs) > 0 then
				return (item 1 of addrs) as text
			end if
		on error
			error "Could not find Mail account named '" & fromInput & "'."
		end try
	end tell
	error "Mail account '" & fromInput & "' has no configured email addresses."
end resolveFromAddress

on run argv
	if (count of argv) < 8 then
		error "save-draft.applescript requires at least 8 arguments."
	end if

	if application "Mail" is not running then
		error "Mail.app is not running. Open Mail.app first."
	end if

	set draftMode to item 1 of argv
	set fromAccount to item 2 of argv
	set msgSubject to item 3 of argv
	set msgBody to item 4 of argv
	set inReplyToId to item 5 of argv
	set toCount to (item 6 of argv) as integer
	set ccCount to (item 7 of argv) as integer
	set bccCount to (item 8 of argv) as integer

	set toList to {}
	set ccList to {}
	set bccList to {}
	set idx to 9

	repeat toCount times
		set end of toList to (item idx of argv)
		set idx to idx + 1
	end repeat
	repeat ccCount times
		set end of ccList to (item idx of argv)
		set idx to idx + 1
	end repeat
	repeat bccCount times
		set end of bccList to (item idx of argv)
		set idx to idx + 1
	end repeat

	set resolvedFrom to my resolveFromAddress(fromAccount)

	tell application "Mail"
		set targetAccount to missing value
		if resolvedFrom is not "" then
			repeat with acct in (every account)
				try
					set acctAddrs to email addresses of acct
					repeat with a in acctAddrs
						if (a as text) is resolvedFrom then
							set targetAccount to acct
							exit repeat
						end if
					end repeat
				end try
				if targetAccount is not missing value then exit repeat
			end repeat
		end if

		if draftMode is "reply" then
			if inReplyToId is "" then
				error "in_reply_to_id is required when mode is reply."
			end if
			set bareId to inReplyToId
			if bareId starts with "<" and bareId ends with ">" then
				set bareId to text 2 thru -2 of bareId
			end if
			set bracketId to "<" & bareId & ">"

			set origMsg to missing value
			if targetAccount is not missing value then
				set origMsg to my findMessageByRfcId(bareId, bracketId, mailboxes of targetAccount)
			end if
			if origMsg is missing value then
				repeat with acct in (every account)
					set origMsg to my findMessageByRfcId(bareId, bracketId, mailboxes of acct)
					if origMsg is not missing value then exit repeat
				end repeat
			end if
			if origMsg is missing value then
				error "Could not locate original message with RFC 2822 message ID: " & bracketId
			end if

			-- Keep window hidden so Mail preserves writable plain-text content.
			set draftMsg to reply origMsg without opening window
			set visible of draftMsg to false
			if resolvedFrom is not "" then
				set sender of draftMsg to resolvedFrom
			end if
			if msgSubject is not "" then
				set subject of draftMsg to msgSubject
			end if
			set content of draftMsg to msgBody
		else if draftMode is "new" then
			set draftMsg to make new outgoing message with properties {subject:msgSubject, content:msgBody, visible:false}
			if resolvedFrom is not "" then
				set sender of draftMsg to resolvedFrom
			end if
		else
			error "Unsupported draft mode: " & draftMode
		end if

		repeat with addr in toList
			make new to recipient at end of to recipients of draftMsg with properties {address:(addr as text)}
		end repeat
		repeat with addr in ccList
			make new cc recipient at end of cc recipients of draftMsg with properties {address:(addr as text)}
		end repeat
		repeat with addr in bccList
			make new bcc recipient at end of bcc recipients of draftMsg with properties {address:(addr as text)}
		end repeat

		set finalSubject to ""
		try
			set finalSubject to (subject of draftMsg) as text
		end try

		set finalSender to resolvedFrom
		try
			set finalSender to (sender of draftMsg) as text
		end try

		set finalTo to {}
		try
			repeat with r in (to recipients of draftMsg)
				set end of finalTo to (address of r) as text
			end repeat
		end try

		set finalCc to {}
		try
			repeat with r in (cc recipients of draftMsg)
				set end of finalCc to (address of r) as text
			end repeat
		end try

		set finalBcc to {}
		try
			repeat with r in (bcc recipients of draftMsg)
				set end of finalBcc to (address of r) as text
			end repeat
		end try

		set draftNumericId to ""
		try
			set draftNumericId to (id of draftMsg) as text
		end try

		save draftMsg
		try
			close draftMsg saving yes
		end try

		set draftRfcId to ""
		try
			set candidateDrafts to {}
			if targetAccount is not missing value then
				try
					set dBox to mailbox "Drafts" of targetAccount
					set candidateDrafts to (messages of dBox whose subject is finalSubject)
				end try
			end if
			if (count of candidateDrafts) is 0 then
				try
					set candidateDrafts to (messages of drafts mailbox whose subject is finalSubject)
				end try
			end if
			if (count of candidateDrafts) > 0 then
				set latestDraft to item -1 of candidateDrafts
				set draftRfcId to (message id of latestDraft) as text
			end if
		end try
	end tell

	return "{" & ¬
		"\"subject\":" & my jsonEscape(finalSubject) & "," & ¬
		"\"from\":" & my jsonEscape(finalSender) & "," & ¬
		"\"to\":" & my jsonStringArray(finalTo) & "," & ¬
		"\"cc\":" & my jsonStringArray(finalCc) & "," & ¬
		"\"bcc\":" & my jsonStringArray(finalBcc) & "," & ¬
		"\"id\":" & my jsonEscape(draftNumericId) & "," & ¬
		"\"message_id\":" & my jsonEscape(draftRfcId) & ¬
		"}"
end run
