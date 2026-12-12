"""Structure live question instructions without changing evidence or quality gates.

Loaded by each new bridge process, including while the native app is recording.
Only the app's explicit question-generation/review protocol is recognized.
"""

import json

LANGUAGE_PREFIX = "질문과 화면에 보이는 이유·들은 내용(claim.statement)은"
GENERATION_MARKER = "너는 한국어 강의를 듣는 질문 편집자다."
REVIEW_MARKER = "너는 앞선 생성 요청과 독립된 엄격한 질문 심사자다."


def markdown_generation_instruction(instruction):
    """Group the native protocol's rules; never parse or rewrite source data.

    Keep every rule once and preserve the JSON example as the same object.
    Unknown protocol layouts keep their original instruction verbatim.
    """
    sections = [
        (GENERATION_MARKER, "역할과 목표"),
        ("먼저 sources의 원문에서", "강의 근거와 질문의 연결"),
        ("questions의 rejected=true는", "좋은 질문을 고르는 기준"),
        (LANGUAGE_PREFIX, "쉬운 한국어로 쓰는 기준"),
        ("question_preferences는", "사용자 평가와 직접 입력한 기준 반영"),
        ("question은 자연스러운 한국어", "출력 형식"),
        ("실시간 응답 크기:", "출력 전 마지막 확인"),
    ]
    groups = {title: [] for _, title in sections}
    seen, current = set(), None
    for line in instruction.splitlines():
        line = line.strip()
        if not line:
            continue
        for prefix, title in sections:
            if line.startswith(prefix):
                if title in seen:
                    return instruction
                seen.add(title)
                current = title
                break
        if current is None:
            return instruction
        groups[current].append(line)
    if len(seen) != len(sections):
        return instruction

    output = []
    for _, title in sections:
        output.append("## " + title + "\n")
        for line in groups[title]:
            if line.startswith("JSON만 반환한다: "):
                try:
                    example = json.loads(line.split(": ", 1)[1])
                except (ValueError, TypeError):
                    return instruction
                pretty = json.dumps(example, ensure_ascii=False, indent=2)
                output.append("- JSON만 반환한다:\n\n  ```json\n"
                              + "\n".join("  " + row for row in pretty.splitlines())
                              + "\n  ```")
            else:
                output.append("- " + line)
        output.append("")
    return "\n".join(output).rstrip()


def live_question_prompt(prompt):
    if not prompt.startswith(LANGUAGE_PREFIX) or "\n자료:\n" not in prompt:
        return prompt, None
    instruction, data = prompt.split("\n자료:\n", 1)
    if GENERATION_MARKER in instruction:
        instruction = instruction.replace("중요한 주장·추천·사례·해석을 최대6개", "중요한 주장·추천·사례·해석을 최대2개")
        instruction = instruction.replace(
            "서로 다른 질문 후보를 최대8개 만든다. 보통6~8개를 탐색하되",
            "서로 다른 질문 후보를 최대2개 만든다. 가장 중요한 두 의문만 선별하되")
        instruction += """

        실시간 응답 크기: claims 최대2개, candidates 최대2개다. 각 주장에 핵심 질문 하나만 쓴다. 후보 개수를 채우지 마라.
        question뿐 아니라 claim.statement도 전문 용어를 일상 표현으로 풀어라. '함수 실행 지역'은 '자료를 가져오는 프로그램을 어느 나라에서 돌릴지', '엔티티와 값 객체'는 '표의 한 줄로 따로 관리할 대상과 그 안의 한 칸에 적을 정보'처럼 실제 뜻으로 쓴다. 이 예시의 주제를 입력에 없는 강의로 가져오지 마라.
        내보내기 전 질문·강의에서 나온 말 두 문장만 다시 읽고, 낯선 용어·암묵적인 가정·이미 답한 내용을 스스로 고쳐라. 알아듣기 어려운 ASR 단어를 복원해야 성립하는 후보는 다른 확실한 근거가 없으면 버린다.
        인용문은 실제 원문 그대로 유지하고, 쉬운 표현은 statement와 question에만 적용한다. 형식·근거·통찰 기준을 낮추지 마라.
        """
        structured = markdown_generation_instruction(instruction)
        policy = "generation-markdown-v2" if structured != instruction else "generation-compact-v1"
        return structured + "\n자료:\n" + data, policy
    if REVIEW_MARKER in instruction:
        instruction += """

        실시간 검토의 응답만 간결하게 쓴다. 모든 후보 ID와 기존 심사 필드는 빠짐없이 유지한다.
        plain_meaning은12~100자, lecture_connection은16~140자, reason은8~140자 정도로 핵심만 쓴다. 문제가 있으면 unclear_expressions·missing_links에 구체적인 문제를 짧게 적는다. 문제를 없다고 바꾸거나 생략하지 마라.
        evidence는 판단에 꼭 필요한 원문 인용1개를 우선 사용하고 추가 근거가 필요할 때만2~3개를 쓴다. 실제 연속 원문12~400자와 정확한 source_id를 유지한다.
        모든 의미·근거·중복·미해결·중요도·통찰·명료성 기준과 점수 기준은 그대로다. 빠르게 답하려고 점수를 올리거나 부적절한 질문을 통과시키지 마라.
        """
        return instruction + "\n자료:\n" + data, "review-compact-v1"
    return prompt, None
