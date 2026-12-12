import Foundation
import CryptoKit

enum QuestionMethod {
    static let defaultContext = """
    내가 하는 일, 관심 분야, 질문할 때 중요하게 보는 기준을 여기에 적는다.
    질문에서는 강의 주장의 숨은 전제, 근거의 빈틈, 성립 한계와 반례를 파고드는 통찰을 원한다. 내 업무로의 연결은 실제 관련이 있을 때만 필요하다.
    """
    static let instruction = """
    추천 질문의 목적은 강의의 핵심 주장에 있는 빈틈·한계·숨은 전제를 발견하고, 답에 따라 그 주장을 믿거나 적용할 기준을 바꾸는 것이다.
    사용자 맥락과 목표는 선택적 참고다. 모든 질문을 사용자의 사업·교육·Notion·커뮤니티와 연결하지 마라. 개인화·비유·업무 적용을 필수 조건으로 삼지 않는다. 기존 프로필에 업무 적용 관심이 적혀 있어도 매번 연결하라는 뜻이 아니다. 사용자 맥락은 강의 발언이 아니며 요약에 섞지 마라.
    단답으로 끝나는 이름·제품·수치·시점 확인, 단순 정의, 전사 오류 복원, '이 영상은 강의와 무슨 관련인가' 같은 질문을 추천하지 마라.
    강의의 숨은 전제·인과·성립 조건·상충 관계, 병목의 이동과 2차 효과, 다른 업무로 원리를 옮겼을 때의 변화, 판단을 바꿀 검증 실험을 탐색하라.
    강의의 구체적 주장·방법·사례에서 출발해 어떤 전제·근거가 빠졌는지, 결론이 어디까지 성립하는지 묻고 그 빈틈과 답에 따라 달라질 판단을 reason에 적어라.
    사례에서 일반 결론으로 넘어가는 비약, 선택 편향, 상관과 인과의 혼동, 빠진 비교 대상·비용·이해관계, 반례·경계 조건, 다른 설명이 가능한 지점을 우선 살핀다. 명시되지 않은 결함이 실제 있다고 단정하지 말고 확인할 수 있게 질문한다.
    비판을 날카롭게 보이게 하려고 반대 사실이나 규모를 만들어내지 마라. 원문에 효과 없는 시청자 비율이 없으면 '아무 변화 없는 다수 시청자'라고 가정할 수 없다. '변화가 없거나 다른 이유로 변한 시청자까지 포함하면'처럼 미확인 반례를 조건으로 묻는다. 질문 전제의 사실성도 마지막에 검토한다.
    예: '새 공부법을 쓴 뒤 성적이 오른 학생의 사례만 모았다면, 공부법의 효과와 원래 높았던 학습 의욕을 어떻게 분리해서 평가할까?'
    '톱니바퀴가 맞물리듯 내 일에서도', '나무가 자라듯 내 업무도' 같은 표면적 유사성만으로 이어 붙인 적용 질문은 제외한다. 내 맥락을 제거해도 강의 자체를 깊이 이해하게 하는 질문을 우선한다.
    위 예시의 문구를 반복하지 말고 이번 입력에서만 나올 수 있는 질문을 만든다. 원문에 없는 사실을 강사의 주장이나 사용자의 현재 사업 사실로 만들지 마라.
    질문 하나에는 중심 긴장이나 발견 하나를 담는다. 여러 하위 질문을 길게 나열하거나, 근거 없이 거창한 표현으로 포장하지 마라.
    '기술 부족인가 시스템 부재인가' 같은 단순 양자택일과 예/아니오로 끝나는 질문을 피한다. 원인이 작동하는 메커니즘·성립 조건·선택 기준·반증 가능한 실험을 묻는다.
    강의가 AI로 문제를 완전히 해결했다고 말하지 않았으면 그런 인과를 전제로 삼지 마라. 가설은 가설로 두고 검증할 수 있게 묻는다.
    먼저 후보를 비교하고 실제 강의 근거·핵심 논점의 중요도·빈틈의 날카로움·답으로 달라질 판단·비중복성을 평가한다. 단순 트집이나 부정부터 하는 질문을 피하고 각 기준을 충족한 질문만 최대3개 고른다.
    score는 위 기준의 종합1~5점이다. 4점 미만은 제외한다. 좋은 질문이 없으면 questions:[]를 반환한다. 매번3개를 채우지 마라.
    최근 질문·이미 질문한 내용과 사실상 같은 질문은 표현을 바꿔 반복하지 않는다. 광고·잡담·잡음 구간에서는 억지로 새 질문을 만들지 않는다.
    kind는 premise(전제 검토), evidence(근거 점검), boundary(성립 한계), counterexample(반례 탐색), alternative(대안 설명), tradeoff(상충·병목), experiment(검증 실험) 중 하나다. transfer(원리 전이)는 실제로 깊은 연결이 있을 때만 쓴다.
    각 질문은160자 이하이며, reason은 짚은 빈틈과 판단 변화 한 문장, source_ids는 실제 전사 근거다. context_link는 꼭 필요한 개인적 연결이 있을 때만 쓰고 나머지는 빈 문자열로 둔다.
    questions 형식: [{"question":"허를 찌르는 질문","reason":"어떤 빈틈을 확인하며 판단이 달라지는가","kind":"evidence","score":5,"context_link":"","source_ids":["실제문단id"]}]
    """
    static func contextKey(profile: String, goal: String, sessionID: String) -> String {
        SHA256.hash(data: Data(("insight-v4.4\n"+sessionID+"\n"+profile+"\n"+goal).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func referenceRows(_ paragraphs: [Paragraph]) -> [[String: Any]] {
        var seen = Set<String>()
        return (Array(paragraphs.prefix(8)) + Array(paragraphs.suffix(12))).filter { seen.insert($0.id).inserted }.map {
            ["id": $0.id, "start": $0.start, "text": String($0.effectiveText.prefix(600))]
        }
    }
    static func accepts(_ item: SuggestedQuestionPayload, known: Set<String>) -> Bool {
        let question = item.question.trimmingCharacters(in: .whitespacesAndNewlines)
        return (12...160).contains(question.count) && !question.contains("\n")
            && !(item.reason.trimmingCharacters(in: .whitespacesAndNewlines)).isEmpty
            && ["premise", "evidence", "boundary", "counterexample", "alternative", "transfer", "tradeoff", "experiment"].contains(item.kind ?? "")
            && (4...5).contains(item.score ?? 0)
            && !item.source_ids.isEmpty && Set(item.source_ids).isSubset(of: known)
    }
    static func angleTitle(_ kind: String?) -> String {
        ["premise":"전제 검토", "evidence":"근거 점검", "boundary":"성립 한계", "counterexample":"반례 탐색", "alternative":"대안 설명", "transfer":"원리 전이", "tradeoff":"상충·병목", "experiment":"검증 실험"][kind ?? ""] ?? ""
    }
}
