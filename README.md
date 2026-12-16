<p align="center">
  <img src="docs/effi-icon.png" width="104" height="104" alt="Effi">
</p>
<h1 align="center">Effi</h1>
<p align="center">오래 열린 문서를 저장하고, 유휴 앱과 파일을 정리하는 한국어 macOS 유틸리티</p>
<p align="center">
  <a href="https://github.com/skjing123-sketch/Effi/releases/tag/v0.1.1">v0.1.1 개발 버전</a> ·
  <a href="docs/usage.md">사용 안내</a> ·
  <a href="docs/validation.md">검증 결과</a> ·
  <a href="https://github.com/skjing123-sketch/Effi/actions/workflows/macos.yml">빌드 및 테스트</a>
</p>

**자동 저장, 자동 종료, 자동 분류는 처음에 모두 꺼져 있습니다.** 사용할 편집기와 폴더를 직접 선택하세요. Effi는 강제 종료를 요청하거나 휴지통을 비우지 않습니다.

![가상 데이터로 표시한 Effi 개요 화면](docs/dashboard.png)

*화면의 수치와 활동 기록은 사용 예시입니다.*

## 주요 기능

| 기능 | 동작 |
| --- | --- |
| 문서 자동 저장 | 설정한 시간 이상 열린 수정 문서를 원래 편집기에서 저장합니다. 기본은 1일이며 15분부터 30일까지 선택할 수 있습니다. |
| 유휴 문서와 앱 관리 | 저장되지 않은 변경이 없는 문서를 닫고, 허용한 앱에만 정상 종료를 요청합니다. 유휴 목록에서 개별 항목을 직접 닫을 수도 있습니다. |
| 파일 분류 | 선택한 폴더 안에서 스크린샷, Word 문서, 프레젠테이션, 설치 파일 등을 종류별로 이동합니다. 이동 전 미리보기와 최근 20회 이동 취소를 지원합니다. |
| 설치 파일과 미사용 앱 | 오래된 DMG·PKG 파일을 찾고 설치 근거가 부족한 항목은 보호합니다. 미사용 앱은 Finder에서 확인할 수 있습니다. |
| 브라우저 캐시 정리 | 종료된 브라우저의 오래된 HTTP 캐시를 검사하고, 사용자가 선택하면 목록의 파일을 휴지통으로 옮깁니다. |

## 시작하기

macOS 14 이상이 필요합니다. [Apple Silicon용 ZIP](https://github.com/skjing123-sketch/Effi/releases/download/v0.1.1/Effi-macOS-arm64.zip)을 받아 압축을 푼 뒤 Effi.app을 여세요. 개발용 임시 서명을 사용하며 Developer ID 서명과 Apple 공증은 적용하지 않았습니다. 배포본 실행이 차단되면 아래 절차로 소스에서 직접 빌드할 수 있습니다.

### 소스에서 빌드

전체 Xcode를 설치한 Mac에서 다음 명령을 실행하세요. Swift Package Manager를 사용하며 외부 패키지 의존성은 없습니다.

```sh
git clone https://github.com/skjing123-sketch/Effi.git
cd Effi
./Scripts/test.sh
./Scripts/build.sh
open dist/Effi.app
```

빌드 스크립트는 앱과 ZIP을 만들고 압축 해제 후 코드 서명과 실행 파일 일치 여부를 확인합니다. 빌드 경로와 서명은 `EFFI_BUILD_PATH`, `EFFI_OUTPUT`, `DEVELOPER_DIR`, `CODE_SIGN_IDENTITY`로 지정할 수 있습니다.

### 처음 사용할 때

1. **앱과 문서**에서 실행 중인 편집기를 연결하고 macOS 자동화 권한을 확인합니다.
2. **설정**에서 저장 시간과 종료 기준을 정합니다. 자동 저장은 원본에 반영되며 별도 백업을 만들지 않으므로 첫 시험은 사본으로 진행하세요.
3. **파일 분류**에서 폴더를 고르고 예상 이동 경로를 확인합니다. 자동 분류를 켜면 새로 들어오는 파일에도 적용됩니다.
4. 창을 닫아도 메뉴 막대에서 계속 실행됩니다. 메뉴에서 자동 작업을 일시 정지하거나 ⌘Q로 완전히 종료할 수 있습니다.

## 지원 범위

Word(DOCX), Excel(XLSX), PowerPoint(PPTX), 텍스트 편집기(TXT·RTF), Pages(PAGES), Keynote(KEY) 연동을 구현했습니다. 문서 자동화는 사용자 홈 폴더에서 쓰기 가능한 일반 로컬 파일로 제한합니다. HWP·HWPX는 파일 분류만 지원합니다.

Microsoft Office 세 앱의 문서 저장 및 닫기는 실기 시험에서 확인했습니다. 시험용 시간 가속 조건, 45개 자동 테스트와 미검증 항목은 [검증 결과](docs/validation.md)에서 확인할 수 있습니다. Windows 버전은 macOS 안정화 이후 계획입니다.

## 프로젝트 구조

- [EffiCore](Sources/EffiCore)에서 시간 규칙, Apple 이벤트, 파일 이동 및 휴지통 처리를 구현합니다.
- [EffiMac](Sources/EffiMac)에서 SwiftUI 화면, 메뉴 막대와 주기적 점검을 관리합니다.
- [Tests](Tests)에는 코어와 앱 모델의 회귀 테스트가 있습니다.
- [Scripts](Scripts)와 [Resources](Resources)에 빌드 도구, 아이콘 생성 코드, 앱 권한 설정이 있습니다.

설정과 최근 작업 기록은 로컬에 보관합니다. 파일명과 경로가 포함될 수 있으므로 이슈를 등록할 때는 개인 정보를 가려 주세요. 자세한 보호 조건과 제한은 [사용 안내](docs/usage.md)를 참고하세요.
