"""Real rows captured from ifsca.gov.in on 2026-08-27 (trimmed to the fields the parser reads)."""

CIRCULAR_ROWS = [
    {
        "LegalId": 930,
        "LegalTypeId": 5,
        "Title": "Requirement for Fund Management Entities (FMEs) to maintain a website or webpage",
        "PhotoFileID": "b64bc220b28b988fb41d0459994ee804",
        "PhotoFileName": (
            "Circular_Requirement_for_Fund_Management_Entities__FMEs__to_maintain_"
            "a_website_or_webpage_26_Aug_2026_20260827_0806.pdf"
        ),
        "PublishDate": "26/08/2026",
        "RowNum": 404,
        "IssuingAuthorityId": 0,
        "IsActive": True,
        "PaginationRequest": {"TotalRecord": 404},
        # noise fields that must be stripped from raw_payload
        "UserID": 0,
        "EmailId": None,
        "IP_Address": None,
    },
    {
        "LegalId": 929,
        "LegalTypeId": 5,
        "Title": (
            "Extension of timeline for obtaining International Securities "
            "Identification Numbers (ISINs) from a recognised depository in IFSC"
        ),
        "PhotoFileID": "b64bc220b28b988fb41d045999453321",
        "PhotoFileName": "Circular___Extension_of_timeline_for_ISIN_transfer___final_20260825_0503.pdf",
        "PublishDate": "25/08/2026",
        "RowNum": 403,
        "IssuingAuthorityId": 0,
        "IsActive": True,
        "PaginationRequest": {},
    },
    # Edge case: no attachment, HTML entity in the title, unparseable date.
    {
        "LegalId": 901,
        "LegalTypeId": 5,
        "Title": "Master&nbsp;Circular &amp; guidance   note",
        "PhotoFileID": "",
        "PhotoFileName": None,
        "PublishDate": "not-a-date",
        "RowNum": 402,
        "PaginationRequest": {},
    },
    # Edge case: junk row with no title -- must be dropped, not stored blank.
    {"LegalId": 900, "LegalTypeId": 5, "Title": "", "PublishDate": "01/01/2026"},
]

INFORMAL_GUIDANCE_ROWS = [
    {
        "InformalGuidanceId": 6,
        "Title": (
            "Informal Guidance request received from Betafront Financial Services "
            "IFSC Pvt Ltd. seeking guidance on e-wallet accounts"
        ),
        "Date": "23/07/2026",
        "IsActive": True,
        "RowNum": 1,
        "PaginationRequest": {"TotalRecord": 6},
    },
]
